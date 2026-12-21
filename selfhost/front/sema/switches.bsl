//*
switch 的检查和降级（syntax.md 第 7、11 节）：当语句和当值、编译期已知的选中分支、区间和多个值的分支、覆盖检查（穷尽、重复）、
元组匹配、载荷的捕获，降成比较链或跳转表。从 body.bsl 拆出来：收 b: *Body 的自由函数，同一个文件夹里 pub 的直接看得见。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, RawList};
import basalt.syntax.ast;
import .hir;
import .types;
import .code_index.{index_guessed_member, index_builtin};

// switch 当值：结果放进隐藏的局部变量（有期望的类型就是它，没有就按第一个给值的分支）
pub fn switch_value(b: *Body, n: *ast.Node, sw: ast.Switch, expected: ?*Type) *hir.Expr {
    const tt = b.tt();
    const untyped = expected == null or is_err(expected);
    const res = hidden_local(b, "__switch", if (untyped) tt.error_t else expected.!, n.span);
    res.is_mut = true;
    const blk = new_block(b, n.span);
    blk.stmts.push(b.al(), var_stmt(b, n.span, res, null));
    if (switch_lower(b, n, sw, res, untyped)) |s| blk.stmts.push(b.al(), s);
    return stmt_expr(b, res.ty, n.span, blk, local_ref(b, res, n.span));
}

// 分支里的值：编译期常量，落到被 switch 的类型上
fn switch_const(b: *Body, item: *ast.Node, sty: *Type) ?i512 {
    const e = ct_known(expr(b, item, sty));
    if (is_err(e.ty)) return null;
    switch (e.data) {
        .bool_ => |v| return if (v) 1 else 0,
        .int => |v| return v,
        else => {
            // 常量的名字（模块的常量、类型里的常量）、Kind.a as u8 这类：检查时折不出来的交给解释器算
            if (ct_eval(b, e, b.at(item.span), true)) |k| {
                switch (k.data) {
                    .bool_ => |v| return if (v) 1 else 0,
                    .int => |v| return v,
                    else => {},
                }
            }
            rep(b, "S019", item.span, $"a switch prong needs a compile-time constant");
            return null;
        },
    }
}

// switch 的内部表示仍用闭区间。先检查空区间，避免在最小值或最大值处对端点作越界运算。
fn switch_bounds(b: *Body, item: *ast.Node, t: *Type) ?hir.Range {
    const r = item.data.switch_range;
    const tag = types.int_repr(t) ?? return null;
    const info = tag.data.int;
    const domain = info.switch_domain();
    if ((r.lo == null or r.hi == null) and domain == null) {
        rep(b, "S002", item.span, $"an unbounded pattern needs an integer type of at most 511 bits");
        return null;
    }
    var lo = if (r.lo) |x| switch_const(b, x, t) ?? return null else domain.!.lo;
    var hi = if (r.hi) |x| switch_const(b, x, t) ?? return null else domain.!.hi;
    if (lo > hi or (lo == hi and ((r.lo != null and r.open_left) or (r.hi != null and !r.inclusive)))) {
        rep(b, "S002", item.span, $"the range is empty (its start is bigger than its end)");
        return null;
    }
    if (r.lo != null and r.open_left) lo += 1;
    if (r.hi != null and !r.inclusive) hi -= 1;
    if (lo > hi) {
        rep(b, "S002", item.span, $"the interval contains no integer");
        return null;
    }
    return .{ .lo, .hi };
}

const SeenRange = struct { lo: i512, hi: i512 };

// 编译期就知道的被 switch 的值（ct_key）：整数（枚举、bool、联合的标签按它们的值）或者名字（错误、字符串）
const CtKey = struct {
    int: i512 = 0,
    name: ?[]const u8 = null,

    fn matches(self: CtKey, v: i512) bool {
        return self.name == null and self.int == v;
    }

    fn in_range(self: CtKey, lo: i512, hi: i512) bool {
        return self.name == null and lo <= self.int and self.int <= hi;
    }

    fn named(self: CtKey, s: []const u8) bool {
        return self.name != null and self.name.! == s;
    }
};

// 编译期的 switch 的一个分支：对上了没有，联合的变体（走到它时绑捕获用）
const CtProng = struct { pi: usize, hit: bool, variants: []u32 };

// 被 switch 的值编译期就知道时它的样子（builtin.os、#type_kind(T)、常量）；不知道是 null
fn ct_key(b: *Body, subj: *hir.Expr, ut: ?*types.UnionInfo) ?CtKey {
    const k = ct_value(b, subj);
    switch (k.data) {
        .int => |v| return .{ .int = v },
        .bool_ => |v| return .{ .int = if (v) 1 else 0 },
        .str => |s| return .{ .name = s },
        .error_const => |name| return .{ .name },
        .union_init => |u| {
            const t = ut ?? return null;
            return .{ .int = t.tag.!.data.enum_.members.items[u.variant].value as i512 };
        },
        else => return null,
    }
}

// 被 switch 的值：分支绑捕获要用
const Subject = struct { subj: *hir.Expr, sty: *Type, ut: ?*types.UnionInfo, usable: bool, tup: bool };

// 一个分支查出来的：body 绑捕获、判守卫；有守卫时体在 inner 里（命中守卫才跑），没有时 inner 就是 body
const ProngBody = struct { body: *hir.Block, inner: *hir.Block, guard: ?*hir.Expr };

// 一个分支：先绑捕获（守卫里能用），再判守卫，再是体；当值时（result）体的值赋给它，typed 记着 result 的类型定了没有
fn prong_body(b: *Body, pr: *ast.Prong, s: Subject, variants: []u32, tuple_variants: []i32, result: ?*hir.Local, typed: *bool) ProngBody {
    const tt = b.tt();
    const body_span = if (pr.body) |x| x.span else pr.span;
    const body = new_block(b, body_span);
    b.push_scope();
    for *c in pr.captures {
        if (s.tup and pr.items.len != 1) {
            rep(b, "S002", c.span, $"a capture on a tuple's switch goes with a prong of one pattern");
            bind_capture(b, c, error_expr(b, c.span), body);
            continue;
        }
        const payload = if (s.tup) tuple_capture(b, c, s.sty, s.subj, tuple_variants) else capture_payload(b, c, s.ut, s.usable, variants, s.subj);
        bind_capture(b, c, payload, body);
    }
    const guard: ?*hir.Expr = if (pr.guard) |g| expr(b, g, tt.bool_t) else null;
    const inner = if (guard != null) new_block(b, body_span) else body;
    if (pr.body) |pb| {
        if (result != null and !ends_flow(pb)) {
            const res = result;
            const v = if (typed.*) expr(b, pb, res.ty) else check(b, pb, null);
            var val = v;
            if (!typed.* and v.ty.data != .noreturn) {
                if (v.ty.is_untyped()) {
                    rep(b, "S006", pb.span, $"the switch gives a literal; it needs a type to land on: 'const x: T = switch …'");
                    val = error_expr(b, pb.span);
                }
                res.ty = val.ty;
                typed.* = true;
            }
            if (val.ty.data == .noreturn) {
                inner.stmts.push(b.al(), st(b, pb.span, .{ .expr = val }));
            } else {
                inner.stmts.push(b.al(), st(b, pb.span, .{ .assign = .{ .lhs = local_ref(b, res, pb.span), .rhs = val } }));
            }
        } else if (stmt(b, pb)) |x| {
            inner.stmts.push(b.al(), x);
        }
    }
    b.pop_scope();
    return .{ .body, .inner, .guard };
}

// 处理过的闭区间是不是盖住了这个整数类型的全部值
fn covers_all(b: *Body, seen: []SeenRange, t: *Type) bool {
    const domain = t.data.int.switch_domain() ?? return false;
    const sorted = mem.dupe(b.al(), SeenRange, seen);
    sorted.sort_by(less_range);
    var need = domain.lo;
    for r in sorted {
        if (need < r.lo) return false; // 中间有空
        if (r.hi >= need) {
            if (r.hi == domain.hi) return true;
            need = r.hi + 1;
        }
    }
    return false;
}

fn less_range(x: *const SeenRange, y: *const SeenRange) bool {
    return x.lo < y.lo;
}

// switch 当语句（result 为空），或者当值（每个给值的分支把值赋给 result；infer 时 result 的类型由第一个给值的分支定）。
// 有守卫、按字符串或者元组分支时按顺序展开成一串 if（每个分支的匹配条件 + 守卫，命中的跑完跳出），不然是 LLVM 的 switch
// 类型分支按实际类型匹配，别名等价，跨模块的同名类型不相等。
pub fn choice_index(b: *Body, u: *types.UnionInfo, item: *ast.Node) ?usize {
    if (item.data == .null_lit) {
        if (u.variant_index("null")) |i| return i;
        rep(b, "S002", item.span, $"'{u.named.display}' does not include null");
        return null;
    }
    const t = resolve_type(b.ctx(), item);
    if (is_err(t)) return null;
    for v, i in u.variants.items, [0..) {
        if (v.name != "null" and v.payload == t) return i;
    }
    rep(b, "S002", item.span, $"'{tname(b, t)}' is not an alternative of '{u.named.display}'");
    return null;
}

pub fn switch_lower(b: *Body, n: *ast.Node, sw: ast.Switch, result: ?*hir.Local, untyped: bool) ?*hir.Stmt {
    const tt = b.tt();
    const w = b.x.c.w;
    b.runtime_depth += 1;
    defer b.runtime_depth -= 1;
    const outer = new_block(b, n.span);
    b.push_scope();
    defer b.pop_scope();
    var subj = check(b, sw.operand, null);
    if (subj.ty.data == .untyped_int) subj = coerce(b, subj, tt.int_t(64, true, false));
    var sty = subj.ty;
    const ut: ?*types.UnionInfo = if (sty.data == .union_) sty.data.union_ else null;
    const et: ?*types.EnumInfo = if (sty.data == .enum_) sty.data.enum_ else null;
    const es = sty.data == .error_set; // 对接住的错误 switch
    const is_bool = sty.data == .bool_;
    const is_str = types.is_string(sty);
    const tup = sty.data == .struct_ and sty.data.struct_.shape == .tuple; // switch (.{ a, b })：元组上逐个元素匹配
    var usable = ut != null or sty.is_int() or et != null or is_bool or es or is_str or tup;
    if (et != null and et.flags) { // 值是成员的组合，不是一个成员
        rep(b, "S002", sw.operand.span, $"can't switch on flags ({tname(b, sty)} is a set of members); test them with '.{et.members.items[0].name}'");
        usable = false;
        sty = tt.error_t;
    } else if (!usable and !is_err(sty)) {
        rep(b, "S002", sw.operand.span, $"can't switch on {tname(b, sty)} (switch takes integers, enums, unions, errors, strings, bool and tuples of them)");
    }
    if (!usable) { // LSP 的占位实例里猜的类型参数：分支里的 .名字 照样着色（暂定）
        for pr in sw.prongs {
            for it in pr.items {
                if (it.data != .enum_lit) continue;
                if (name_span_at_end(b, it.span, it.data.enum_lit)) |at| index_guessed_member(b, at, sty, it.data.enum_lit, .enum_member);
            }
        }
    }
    var guarded_any = false;
    for pr in sw.prongs { guarded_any = guarded_any or pr.guard != null; }
    // 被 switch 的值编译期就知道（builtin.os、#type_kind(T)、常量）：分支的项照常查（重复、穷尽），体只查走到的那个，
    // 别的不查也不生成（同 Zig，同编译期就知道条件的 if）。带标签的（运行时再分派）、有守卫的、按元组分的照常
    const ct: ?CtKey = if (usable and sw.label.len == 0 and !guarded_any and !tup) ct_key(b, subj, ut) else null;
    const kc = ct ?? CtKey{};
    var ct_prongs = List(CtProng).init(b.al());
    defer ct_prongs.deinit();
    // 带标签的 switch（sw: switch (x) { … continue :sw y; … }，syntax.md 第 7 节，同 Zig 0.14）：被 switch 的值放进隐藏的变量，
    // 整个包在一个循环里；continue :sw y 把 y 写进去再分派一次，分支走完跳出循环
    var dispatch_loop: ?*hir.While = null;
    if (sw.label.len != 0) {
        for pr in sw.prongs {
            for c in pr.captures {
                if (c.by_ref) rep(b, "S002", c.span, $"a labeled switch dispatches on its own copy of the value: capture by value ('|x|')");
            }
        }
        const cur = hidden_local(b, "__dispatch", sty, sw.operand.span);
        cur.is_mut = true;
        outer.stmts.push(b.al(), var_stmt(b, sw.operand.span, cur, subj));
        subj = local_ref(b, cur, sw.operand.span);
        dispatch_loop = new_while(b);
        b.loops.push(b.al(), .{ .label = sw.label, .w = dispatch_loop.!, .dispatch = cur });
    }
    // 只算一次：不是位置的先存进隐藏变量（联合的捕获要从它取载荷）；编译期的 switch 不分派，只有联合要
    if (usable and !is_place(subj) and (ct == null or ut != null)) {
        const tmp = hidden_local(b, "__subject", sty, sw.operand.span);
        outer.stmts.push(b.al(), var_stmt(b, sw.operand.span, tmp, subj));
        subj = local_ref(b, tmp, sw.operand.span);
    }
    const key_t = if (ut != null) ut.tag.! else sty;
    const key = if (ut != null) mk_at(b, key_t, subj.span, .{ .tag_of = subj }) else subj;
    const facts = Subject{ .subj, .sty, .ut, .usable, .tup };
    const chain = guarded_any or is_str or tup;
    var tuple_all = false; // 元组：有没有全是 _ 、不带守卫的分支（算穷尽）
    const once = new_while(b); // 展开时：命中的分支跑完 break 出这个块
    once.once = true;
    const chain_body = new_block(b, n.span);
    var else_block: ?*hir.Block = null;
    var cases = List(hir.SwitchCase).init(b.al());
    var otherwise: ?*hir.Stmt = null;
    var otherwise_hint: hir.Hint = .none;
    var seen: RawList(SeenRange) = .{}; // 已经处理的值（带守卫的分支只查有没有被前面盖住，不算处理过）
    defer seen.deinit(b.al());
    var seen_names: RawList([]const u8) = .{}; // 错误名字、字符串
    defer seen_names.deinit(b.al());
    var has_else = false;
    var typed = !untyped;
    const prongs = expand_prongs(b, sw, ut);
    var group_mark: usize = 0;
    for *xp, pi in prongs, [0..) {
        const pr = &xp.prong;
        if (xp.group >= 0 and (pi == 0 or prongs[pi - 1].group != xp.group)) group_mark = w.diags.items.len;
        const guarded = pr.guard != null;
        var values = List(i512).init(b.al());
        var errors = List([]const u8).init(b.al());
        var ranges = List(hir.Range).init(b.al());
        var variants = List(u32).init(b.al());
        var tuple_variants: RawList(i32) = .{}; // 元组：每个位置匹配的联合变体（没有是 -1）
        var match: ?*hir.Expr = null; // 展开时这个分支的匹配条件
        var hit = false; // 编译期的 switch：这个分支对上了
        if (pr.is_else) {
            if (has_else) rep(b, "S003", pr.span, $"a switch has only one 'else' prong");
            if (pr.guard) |g| rep(b, "S002", g.span, $"the 'else' prong can't have a guard");
            has_else = true;
        }
        for item in pr.items {
            if (!usable) break;
            if (tup) {
                const m = tuple_match(b, item, sty, subj, &tuple_variants);
                if (m == null) continue; // 一个模式时捕获用它
                if (m.data == .bool_ and !guarded) tuple_all = true;
                match = any_of(b, match, m);
                continue;
            }
            if (es) { // error.name：按名字记，编号生成时查；会不会出现等推断完核对（errsets.bsl）
                if (item.data != .error_lit) {
                    rep(b, "S002", item.span, $"a prong on an error names it: 'error.name'");
                    continue;
                }
                const name = item.data.error_lit;
                b.x.c.w.note_error(name);
                if (b.x.c.w.opts.index != null) index_builtin(b.x.c, .{ .unit = b.x.c.unit, .begin = item.span.end - name.len as u32, .end = item.span.end }, fmt.alloc_print(b.al(), $"error.{name}"), .enum_member, b.x.c.w.error_decls.get(name) ?? .{}); // 同 error_lit
                if (!mark_name(b, &seen_names, name, item.span, fmt.alloc_print(b.al(), $"'error.{name}'"), guarded)) continue;
                errors.push(name);
                hit = hit or kc.named(name);
                match = any_of(b, match, eq_key(b, key, mk(b, sty, item.span, .{ .error_const = name }), item.span));
                continue;
            }
            if (is_str) {
                const e = expr(b, item, sty);
                if (e.data != .str) {
                    if (!is_err(e.ty)) rep(b, "S019", item.span, $"a switch prong needs a compile-time constant (a string literal)");
                    continue;
                }
                if (mark_name(b, &seen_names, e.data.str, item.span, fmt.alloc_print(b.al(), $"\"{e.data.str}\""), guarded)) {
                    match = any_of(b, match, eq_key(b, key, e, item.span));
                    hit = hit or kc.named(e.data.str);
                }
                continue;
            }
            if (item.data == .switch_range) {
                if (!sty.is_int()) {
                    rep(b, "S002", item.span, $"an interval ('in [a..b]') works on integers");
                    continue;
                }
                const bounds = switch_bounds(b, item, sty) ?? continue;
                const lo = bounds.lo;
                const hi = bounds.hi;
                if (!mark_seen(b, &seen, lo, hi, item.span, "part of this range", guarded)) continue;
                ranges.push(.{ .lo, .hi });
                hit = hit or kc.in_range(lo, hi);
                const ge = mk(b, tt.bool_t, item.span, .{ .compare = .{ .op = .ge, .lhs = key, .rhs = mk(b, key_t, item.span, .{ .int = lo }) } });
                const le = mk(b, tt.bool_t, item.span, .{ .compare = .{ .op = .le, .lhs = key, .rhs = mk(b, key_t, item.span, .{ .int = hi }) } });
                match = any_of(b, match, mk(b, tt.bool_t, item.span, .{ .logical = .{ .is_and = true, .lhs = ge, .rhs = le } }));
                continue;
            }
            var v: i512 = 0;
            var what: []const u8 = "";
            if (ut != null) {
                var i: usize = undefined;
                if (xp.variant) |known| i = known else if (ut.choice) i = choice_index(b, ut, item) ?? continue else {
                    if (item.data != .enum_lit) {
                        rep(b, "S002", item.span, $"a union's prong names a variant: '.name'");
                        continue;
                    }
                    const name = item.data.enum_lit;
                    const found = ut.variant_index(name);
                    if (found == null) {
                        rep(b, "S012", item.span, $"'{ut.named.display}' has no variant '{name}'");
                        continue;
                    }
                    member_use(b, .{ .begin = item.span.end - name.len as u32, .end = item.span.end }, sty, name, false);
                    i = found;
                }
                variants.push(i as u32);
                v = ut.tag.!.data.enum_.members.items[i].value as i512;
                const name = ut.variants.items[i].name;
                what = if (ut.choice) name else fmt.alloc_print(b.al(), $"'.{name}'");
            } else {
                v = switch_const(b, item, sty) ?? continue;
                what = if (item.data == .enum_lit) fmt.alloc_print(b.al(), $"'.{item.data.enum_lit}'") else if (is_bool) (if (v == 0) "false" else "true") else fmt.alloc_print(b.al(), $"{v}");
            }
            if (!mark_seen(b, &seen, v, v, item.span, what, guarded)) continue;
            values.push(v);
            hit = hit or kc.matches(v);
            const k = if (is_bool) mk(b, tt.bool_t, item.span, .{ .bool_ = v != 0 }) else mk(b, key_t, item.span, .{ .int = v });
            match = any_of(b, match, eq_key(b, key, k, item.span));
        }
        if (ct != null) { // 编译期的 switch：知道走哪个以后再查体（else 要等别的都没对上）
            ct_prongs.push(.{ .pi, .hit, .variants = mem.dupe(b.al(), u32, variants.items) });
            if (xp.group >= 0 and (pi + 1 == prongs.len or prongs[pi + 1].group != xp.group)) w.dedupe(group_mark);
            tuple_variants.deinit(b.al());
            variants.deinit();
            continue;
        }
        const body_span = if (pr.body) |x| x.span else pr.span;
        const prong_hint = branch_hint(b, pr.body); // 分支体第一句的 #branch_hint：整数的 switch 生成时出权重，按一串 if 比的换算到条件上
        const pb = prong_body(b, pr, facts, variants.items, tuple_variants.items, result, &typed);
        const body = pb.body;
        const inner = pb.inner;
        const guard = pb.guard;
        if (chain) {
            inner.stmts.push(b.al(), st(b, pr.span, .{ .break_ = .{ .target = once } }));
            if (guard != null) body.stmts.push(b.al(), st(b, pr.guard.!.span, .{ .if_ = .{ .cond = guard, .then = st(b, body_span, .{ .block = inner }), .otherwise = null } }));
            if (pr.is_else) {
                else_block = body; // else 放到最后
            } else if (match) |m| {
                chain_body.stmts.push(b.al(), st(b, pr.span, .{ .if_ = .{ .cond = hinted(b, m, prong_hint, .none, pr.span), .then = st(b, body_span, .{ .block = body }), .otherwise = null } }));
            }
        } else if (pr.is_else) {
            otherwise = st(b, body_span, .{ .block = body });
            otherwise_hint = prong_hint;
        } else {
            cases.push(.{ .values = values.to_owned_slice(), .errors = errors.to_owned_slice(), .ranges = ranges.to_owned_slice(), .body = st(b, body_span, .{ .block = body }), .hint = prong_hint });
        }
        if (xp.group >= 0 and (pi + 1 == prongs.len or prongs[pi + 1].group != xp.group)) w.dedupe(group_mark);
        tuple_variants.deinit(b.al());
        variants.deinit();
    }
    const ct_then: ?*hir.Stmt = if (ct != null) ct_prong(b, prongs, ct_prongs.items, facts, result, &typed) else null;
    if (result != null) {
        if (!typed) result.ty = tt.noreturn_t; // 每个分支都走不到后面
    }
    // 穷尽（编译期查）：枚举、联合的每个成员；整数、bool 的每个值；字符串要有 else；错误按推断的种类（下面记一笔）
    if (usable and !has_else) {
        if (tup) {
            if (!tuple_all) rep(b, "S021", n.span, $"a switch on a tuple needs an 'else' prong (or one of all '_'): combinations aren't checked");
        } else if (is_str) {
            rep(b, "S021", n.span, $"a switch on strings needs an 'else' prong");
        } else if (es) {
            // 种类要等函数体都查完才推得出（下面记一笔）；认不出时在那时报“要 else”
            if (b.func == null or ct != null) rep(b, "S021", n.span, $"switch on any error needs an 'else' prong");
        } else if (ut != null or et != null) {
            const members = if (ut != null) ut.tag.!.data.enum_.members.items else et.!.members.items;
            var missing = List(u8).init(b.al());
            for m in members {
                var hit = false;
                for r in seen.items { hit = hit or (r.lo <= m.value and m.value <= r.hi); }
                if (hit) continue;
                if (missing.items.len != 0) missing.append_slice(", ");
                missing.append_slice(m.name);
            }
            if (missing.items.len != 0) rep(b, "S021", n.span, $"switch doesn't handle {missing.items} (or add an 'else' prong; guarded prongs don't count)");
            missing.deinit();
        } else if (is_bool) {
            if (!covers_all(b, seen.items, tt.int_t(1, false, false))) rep(b, "S021", n.span, $"switch on {tname(b, sty)} needs an 'else' prong: not every value is handled");
        } else if (!covers_all(b, seen.items, sty)) {
            rep(b, "S021", n.span, $"switch on {tname(b, sty)} needs an 'else' prong: not every value is handled");
        }
    }
    if (usable and es and ct == null and b.func != null) {
        const handled = mem.dupe(b.al(), []const u8, seen_names.items);
        b.x.c.w.error_switches.push(b.x.c.w.a, .{ .func = b.func.!, .subject = subj, .handled, .has_else, .span = b.at(n.span) });
        if (!has_else) { // 核对过就走不到；万一走到了停下报错，不当成不可达
            const why = mk(b, tt.slice(tt.u8_t(), true), n.span, .{ .str = "an error outside the inferred set reached this switch" });
            const stop = st(b, n.span, .{ .expr = intrinsic(b, tt.noreturn_t, n.span, .panic, &.{why}) });
            if (chain) {
                const blk = new_block(b, n.span);
                blk.stmts.push(b.al(), stop);
                else_block = blk;
            } else {
                otherwise = stop;
            }
        }
    }
    if (ct != null) { // 编译期的 switch：同编译期的 if，包在 if (true) 里（走到的那支走不下去时后面的不查，见 push_stmts）
        const then = ct_then ?? st(b, n.span, .unreachable_); // 没有对上的分支：不穷尽，上面报过
        outer.stmts.push(b.al(), st(b, n.span, .{ .if_ = .{ .cond = mk(b, tt.bool_t, n.span, .{ .bool_ = true }), .then, .otherwise = null } }));
        return st(b, n.span, .{ .block = outer });
    }
    var dispatch = st(b, n.span, .{ .switch_ = .{ .subject = key, .cases = cases.to_owned_slice(), .otherwise, .otherwise_hint } });
    if (chain) {
        // 没有 else 时前面的分支盖住了全部的值（检查过）：走到这里是 bug
        if (else_block) |eb| {
            chain_body.stmts.push(b.al(), st(b, n.span, .{ .block = eb }));
        } else {
            chain_body.stmts.push(b.al(), st(b, n.span, .unreachable_));
        }
        once.body = st(b, n.span, .{ .block = chain_body });
        dispatch = st(b, n.span, .{ .while_ = once });
    }
    if (dispatch_loop) |dl| {
        const body = new_block(b, n.span);
        body.stmts.push(b.al(), dispatch);
        body.stmts.push(b.al(), st(b, n.span, .{ .break_ = .{ .target = dl } })); // 分支走完：出去
        dl.body = st(b, n.span, .{ .block = body });
        dispatch = st(b, n.span, .{ .while_ = dl });
        _ = b.loops.pop();
    }
    outer.stmts.push(b.al(), dispatch);
    return st(b, n.span, .{ .block = outer });
}

// 编译期的 switch 走到的分支：第一个对上的，都没对上是 else。只查它的体（不算运行时的分支：同编译期的 if，里面能改 comptime var），
// 别的分支的体同不查的那支（inline 展开的几个共用一个体：走到的那个体不再跳过、一个体只跳过一次）。没有对上的是 null
fn ct_prong(b: *Body, prongs: []Expanded, cps: []CtProng, facts: Subject, result: ?*hir.Local, typed: *bool) ?*hir.Stmt {
    var taken: ?usize = null;
    for cp, i in cps, [0..) {
        if (taken == null and cp.hit) taken = i;
    }
    for cp, i in cps, [0..) {
        if (taken == null and prongs[cp.pi].prong.is_else) taken = i;
    }
    const chosen: ?*ast.Node = if (taken) |t| prongs[cps[t].pi].prong.body else null;
    var skipped = List(*ast.Node).init(b.al());
    defer skipped.deinit();
    for cp in cps {
        const body = prongs[cp.pi].prong.body ?? continue;
        if ((chosen != null and chosen == body) or skipped.items.contains(body)) continue;
        skipped.push(body);
        mark_used_in(b, body);
        shadow(b, body, true, prongs[cp.pi].prong.captures, &.{}); // 捕获也登记上（LSP 的着色、跳转）
    }
    const t = taken ?? return null;
    const pr = &prongs[cps[t].pi].prong;
    _ = branch_hint(b, pr.body); // 认下体里的 #branch_hint（查体时不报放错了地方）
    b.runtime_depth -= 1;
    const pb = prong_body(b, pr, facts, cps[t].variants, &.{}, result, typed);
    b.runtime_depth += 1;
    return st(b, if (pr.body) |x| x.span else pr.span, .{ .block = pb.body });
}

// 有捕获的联合分支按各自的载荷类型检查。显式分支沿用源码节点，else 只补尚未覆盖的变体。
const Expanded = struct { prong: ast.Prong, group: i32 = -1, variant: ?usize = null };

fn expand_prongs(b: *Body, sw: ast.Switch, ut: ?*types.UnionInfo) []Expanded {
    var out = List(Expanded).init(b.al());
    for pr, gi in sw.prongs, [0..) {
        if (ut == null or pr.captures.len == 0 or pr.items.len == 1) {
            out.push(.{ .prong = pr });
            continue;
        }
        if (!pr.is_else) {
            for _, j in pr.items, [0..) {
                var p = pr;
                p.items = pr.items[j .. j + 1];
                out.push(.{ .prong = p, .group = gi as i32 });
            }
            continue;
        }
        const u = ut;
        const covered = mem.alloc(b.al(), bool, u.variants.items.len);
        for *flag in covered { flag.* = false; }
        for other in sw.prongs {
            if (other.is_else or other.guard != null) continue;
            for item in other.items {
                const idx = if (u.choice) choice_index(b, u, item) else if (item.data == .enum_lit) u.variant_index(item.data.enum_lit) else null;
                if (idx != null) covered[idx] = true;
            }
        }
        const start = out.items.len;
        for v, k in u.variants.items, [0..) {
            if (covered[k]) continue;
            var p = pr;
            p.is_else = false;
            const lit = mem.create(b.al(), ast.Node);
            lit.* = .{ .span = pr.span, .data = .{ .enum_lit = v.name } };
            p.items = mem.alloc(b.al(), *ast.Node, 1);
            p.items[0] = lit;
            out.push(.{ .prong = p, .group = gi as i32, .variant = k });
        }
        if (out.items.len == start) rep(b, "S002", pr.span, $"no remaining variant to capture");
        mem.free(b.al(), covered);
    }
    return out.to_owned_slice();
}

fn eq_key(b: *Body, key: *hir.Expr, v: *hir.Expr, span: ast.Span) *hir.Expr {
    return mk(b, b.tt().bool_t, span, .{ .compare = .{ .op = .eq, .lhs = key, .rhs = v } });
}

fn any_of(b: *Body, a: ?*hir.Expr, x: *hir.Expr) *hir.Expr {
    const l = a ?? return x;
    return mk_at(b, b.tt().bool_t, x.span, .{ .logical = .{ .is_and = false, .lhs = l, .rhs = x } });
}

// 元组上 switch 的一个分支 .{ p0, p1, … }（syntax.md 第 7 节）：每个位置是 _（不加条件）、联合的变体 / 枚举成员（.name）、
// 编译期的常量、整数的区间；条件 and 起来（全是 _ 时是 true）。variants 的第 i 个是第 i 个位置匹配的变体（捕获拿它的载荷），不是的为 -1
fn tuple_match(b: *Body, item: *ast.Node, tup: *Type, subj: *hir.Expr, variants: *RawList(i32)) ?*hir.Expr {
    const tt = b.tt();
    const info = tup.data.struct_;
    const nf = info.fields.items.len;
    var ok = item.data == .anon_init and item.data.anon_init.len == nf;
    if (ok) {
        for x in item.data.anon_init { ok = ok and x.name.len == 0 and !x.spread; }
    }
    if (!ok) {
        rep(b, "S002", item.span, $"a prong on a tuple of {nf} is '.{{ p0, p1, … }}', one pattern per element ('_' matches anything)");
        return null;
    }
    variants.items = variants.items[0..0];
    for _ in [0..nf) { variants.push(b.al(), -1); }
    var all: ?*hir.Expr = null;
    for x, i in item.data.anon_init, [0..) {
        const p = x.value;
        if (p.data == .ident and p.data.ident == "_") continue;
        const et = info.fields.items[i].ty;
        const elem = mk(b, et, p.span, .{ .field = .{ .base = subj, .index = i as u32 } });
        var cond: *hir.Expr = undefined;
        if (et.data is .union_ u) {
            const k: ?usize = if (p.data == .enum_lit) u.variant_index(p.data.enum_lit) else null;
            if (k == null) {
                if (p.data == .enum_lit) rep(b, "S012", p.span, $"'{u.named.display}' has no variant '{p.data.enum_lit}'") else rep(b, "S002", p.span, $"a union's position names a variant: '.name' (or '_')");
                return null;
            }
            variants.items[i] = k as i32;
            member_use(b, .{ .begin = p.span.end - p.data.enum_lit.len as u32, .end = p.span.end }, et, p.data.enum_lit, false);
            const tag = u.tag.!;
            const tv = mk(b, tag, p.span, .{ .int = tag.data.enum_.members.items[k].value as i512 });
            cond = mk(b, tt.bool_t, p.span, .{ .compare = .{ .op = .eq, .lhs = mk(b, tag, p.span, .{ .tag_of = elem }), .rhs = tv } });
        } else if (p.data == .switch_range) {
            if (!(et.is_int() or et.data == .enum_)) {
                rep(b, "S002", p.span, $"an interval ('in [a..b]') works on integers known at compile time");
                return null;
            }
            const bounds = switch_bounds(b, p, et) ?? return null;
            const lo = mk(b, et, p.span, .{ .int = bounds.lo });
            const hi = mk(b, et, p.span, .{ .int = bounds.hi });
            const ge = mk(b, tt.bool_t, p.span, .{ .compare = .{ .op = .ge, .lhs = elem, .rhs = lo } });
            const le = mk(b, tt.bool_t, p.span, .{ .compare = .{ .op = .le, .lhs = mk(b, et, p.span, .{ .field = .{ .base = subj, .index = i as u32 } }), .rhs = hi } });
            cond = mk(b, tt.bool_t, p.span, .{ .logical = .{ .is_and = true, .lhs = ge, .rhs = le } });
        } else {
            const v = ct_known(expr(b, p, et));
            if (is_err(v.ty)) return null;
            if (!is_constant(v)) {
                rep(b, "S019", p.span, $"a switch prong needs a compile-time constant (or '_')");
                return null;
            }
            cond = mk(b, tt.bool_t, p.span, .{ .compare = .{ .op = .eq, .lhs = elem, .rhs = v } });
        }
        all = if (all) |a| mk(b, tt.bool_t, item.span, .{ .logical = .{ .is_and = true, .lhs = a, .rhs = cond } }) else cond;
    }
    return all ?? mk(b, tt.bool_t, item.span, .{ .bool_ = true });
}

// 元组上 switch 的捕获 |.{ x, _ }|：按位置拿，匹配了变体的位置是它的载荷（没有载荷的是那个元素），别的是那个元素
fn tuple_capture(b: *Body, c: *ast.Capture, tup: *Type, subj: *hir.Expr, variants: []const i32) *hir.Expr {
    if (c.by_ref) {
        rep(b, "S002", c.span, $"'|*x|' doesn't work on a tuple's switch; capture by value");
        return error_expr(b, c.span);
    }
    const info = tup.data.struct_;
    var ts = List(*Type).init(b.al());
    defer ts.deinit();
    var vs = List(*hir.Expr).init(b.al());
    for f, i in info.fields.items, [0..) {
        var elem = mk(b, f.ty, c.span, .{ .field = .{ .base = subj, .index = i as u32 } });
        const k: i32 = if (i < variants.len) variants[i] else -1;
        if (k >= 0) {
            const pt = f.ty.data.union_.variants.items[k as usize].payload;
            if (pt.data != .void_) elem = mk(b, pt, c.span, .{ .payload = .{ .base = elem, .variant = k as u32, .checked = false } });
        }
        ts.push(elem.ty);
        vs.push(elem);
    }
    return mk(b, b.tt().tuple(ts.items), c.span, .{ .struct_init = vs.to_owned_slice() });
}

fn mark_seen(b: *Body, seen: *RawList(SeenRange), lo: i512, hi: i512, span: ast.Span, what: []const u8, guarded: bool) bool {
    for r in seen.items {
        if (!(hi < r.lo) and !(r.hi < lo)) {
            rep(b, "S003", span, $"{what} is already handled");
            return false;
        }
    }
    if (!guarded) seen.push(b.al(), .{ .lo, .hi });
    return true;
}

fn mark_name(b: *Body, seen: *RawList([]const u8), name: []const u8, span: ast.Span, what: []const u8, guarded: bool) bool {
    if (seen.items.contains(name)) {
        rep(b, "S003", span, $"{what} is already handled");
        return false;
    }
    if (!guarded) seen.push(b.al(), name);
    return true;
}

fn ends_flow(n: *const ast.Node) bool {
    return switch (n.data) {
        .return_expr, .break_expr, .continue_expr, .unreachable_lit => true,
        else => false,
    };
}

// 一个分支的捕获拿到的东西：变体的载荷（几个变体的要是同一个类型）；不对时报错、给出过错的值
fn capture_payload(b: *Body, c: *ast.Capture, ut: ?*types.UnionInfo, usable: bool, variants: []u32, subj: *hir.Expr) *hir.Expr {
    const u = ut;
    if (u == null) {
        if (usable) rep(b, "S002", c.span, $"only a union's variant carries a value to capture");
        return error_expr(b, c.span);
    }
    if (variants.len == 0) {
        rep(b, "S002", c.span, $"the 'else' prong has no variant to capture");
        return error_expr(b, c.span);
    }
    const pt = u.variants.items[variants[0]].payload;
    for i in variants {
        if (u.variants.items[i].payload != pt) {
            rep(b, "S002", c.span, $"the variants of this prong carry different types; give each its own prong");
            return error_expr(b, c.span);
        }
    }
    if (pt.data == .void_) {
        rep(b, "S002", c.span, $"'.{u.variants.items[variants[0]].name}' carries no value");
        return error_expr(b, c.span);
    }
    const v = mk(b, pt, c.span, .{ .payload = .{ .base = subj, .variant = variants[0], .checked = false } });
    return if (c.by_ref) addr_of(b, v, c.span) else v;
}
