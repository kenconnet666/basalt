//*
switch 的检查和降级（syntax.md 第 7、11 节）：当语句和当值、编译期已知的选中分支、区间和多个值的分支、覆盖检查（穷尽、重复）、
元组匹配、载荷的捕获，降成比较链或跳转表。从 body.bsl 拆出来：收 b: *Body 的自由函数，同一个文件夹里 pub 的直接看得见。
*//

import std.core.mem;
import std.core.fmt;
import std.core.text.ascii;
import std.core.collections.{List, RawList};
import basalt.syntax.ast;
import basalt.syntax.lexer;
import .lent;
import .hir;
import .types;
import .spelling;
import .code_index.{index_guessed_member, index_builtin, probing, probe_errors, probe_tags};

// switch 当值：结果放进隐藏的局部变量（有期望的类型就是它，没有就由几个分支合成：Landing）
pub fn switch_value(b: *Body, n: *ast.Node, sw: ast.Switch, expected: ?*Type) *hir.Expr {
    const tt = b.tt();
    const mixed = b.mix_at == n;
    const soft = expected != null and b.only_hint == n; // 当一支的值：expected 是前一支的类型，只当提示（同 if_value）
    const untyped = expected == null or is_err(expected) or soft;
    const res = hidden_local(b, "__switch", if (untyped) tt.error_t else expected, n.span);
    res.is_mut = true;
    const blk = new_block(b, n.span);
    blk.stmts.push(b.al(), var_stmt(b, n.span, res, null));
    if (switch_lower(b, n, sw, res, .{ .free = untyped, .mixed, .ty = if (untyped and !soft) null else expected })) |s|
        blk.stmts.push(b.al(), s);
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
        return self.name != null and self.name == s;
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
const Subject = struct { subj: *hir.Expr, sty: *Type, ut: ?*types.UnionInfo, usable: bool, tup: bool }; // tup：元组、切片，一个个元素配

// 一个分支查出来的：body 绑捕获、判守卫；有守卫时体在 inner 里（命中守卫才跑），没有时 inner 就是 body
const ProngBody = struct { body: *hir.Block, inner: *hir.Block, guard: ?*hir.Expr };

// 当值的 switch 的类型：没有期望的类型时由几个分支合成（同 if 的两支）——有类型的合成装得下它们的那个（peer_type：[]u8 和 []const u8
// 是 []const u8），有一支是 null 就包成可选，字面量落到它上面。合成的要看完全部分支才知道，赋值都等 settle 再填
pub const Landing = struct {
    const Give = struct { stmt: *hir.Stmt, node: *ast.Node, value: ?*hir.Expr }; // 赋给 res 的那一句、写在哪、值（null 的没有）

    free: bool = false, // 由分支定的（没有期望的类型）
    mixed: bool = false, // 元组字面量的一格：合不成一种的是 A | B
    ty: ?*Type = null, // 到现在合成的，不算 null；不是 free 的就是期望的
    null_: bool = false, // 有一支是 null
    gives: RawList(Give) = .{},

    // 一支的值：给出赋值的那一句（走不到末尾的直接是它自己）
    fn take(self: *Landing, b: *Body, res: *hir.Local, node: *ast.Node) *hir.Stmt {
        const span = node.span;
        const give = st(b, span, .{ .assign = .{ .lhs = local_ref(b, res, span), .rhs = error_expr(b, span) } });
        if (!self.free) {
            const v = expr(b, node, res.ty);
            give.data.assign.rhs = v;
            if (escaping_local(v)) |l| res.points_to = l; // 哪一支交出局部的地址都算（S031）
            lent.put(b, res, v);
            return if (v.ty.data == .noreturn) st(b, span, .{ .expr = v }) else give;
        }
        if (node.data == .null_lit) {
            self.null_ = true;
            self.gives.push(b.al(), .{ .stmt = give, .node, .value = null });
            return give;
        }
        if (self.ty != null and node.data in .{ .if_expr, .switch_expr }) b.only_hint = node; // 前面的分支的类型只当提示
        if (self.mixed and node.data in .{ .if_expr, .switch_expr }) b.mix_at = node;
        const v = check(b, node, self.ty);
        if (v.ty.data == .noreturn) return st(b, span, .{ .expr = v });
        self.gives.push(b.al(), .{ .stmt = give, .node, .value = v });
        if (v.ty.is_untyped()) return give;
        const old = self.ty ?? v.ty;
        self.ty = if (old.data == .enum_literal) v.ty else peer_or_choice(b, old, v.ty, self.mixed) ?? old; // 合不成的在 settle 里照头一个的类型报
        res.ty = self.ty.!;
        return give;
    }

    // 类型定了：每一支转过去。一个有类型的也没有（全是字面量）报 S006；都走不到后面的是 noreturn
    fn settle(self: *Landing, b: *Body, res: *hir.Local) void {
        if (!self.free) return;
        if (self.gives.items.len == 0) { res.ty = b.tt().noreturn_t; return; }
        const t = self.ty ?? {
            rep(
                b, "S006", self.gives.items[0].node.span,
                $"the switch gives a literal; it needs a type to land on: 'const x: T = switch …'"
            );
            res.ty = b.tt().error_t;
            return;
        };
        res.ty = if (self.null_) or_null(b, t, self.mixed) else t;
        for g in self.gives.items {
            g.stmt.data.assign = .{
                .lhs = local_ref(b, res, g.node.span),
                .rhs = if (g.value) |v| coerce(b, v, res.ty) else expr(b, g.node, res.ty)
            };
            if (escaping_local(g.stmt.data.assign.rhs)) |l| res.points_to = l;
            lent.put(b, res, g.stmt.data.assign.rhs);
        }
    }
};

// 一个分支：先绑捕获（守卫里能用），再判守卫，再是体；当值时（result）体的值赋给它，landing 记着 result 的类型定了没有
fn prong_body(
    b: *Body, pr: *ast.Prong, s: Subject, variants: []u32, tuple_variants: []i32, result: ?*hir.Local, landing: *Landing
) ProngBody {
    const tt = b.tt();
    const body_span = if (pr.body) |x| x.span else pr.span;
    const body = new_block(b, body_span);
    body.keeps = result != null;
    open_capture(b);
    const bound_from = body.stmts.items.len;
    for *c in if (pr.captures.len > 1) one_capture(b, pr, s, variants) else pr.captures {
        if (s.tup and pr.items.len != 1) {
            rep(b, "S002", c.span, $"a capture on a {tuple_or_slice(s.sty)}'s switch goes with a prong of one pattern");
            bind_capture(b, c, error_expr(b, c.span), body);
            continue;
        }
        const payload = if (s.tup) tuple_capture(b, c, pr.items[0], s.sty, s.subj, tuple_variants)
            else capture_payload(b, c, s.ut, s.usable, variants, s.subj, from_else(pr));
        bind_capture(b, c, payload, body);
    }
    // 给捕获赋值的那几条语句的位置记在 switch 那一行上（不是分支这一行）：断点下在 `.list => |items| …` 这一行时落在赋值以后，
    // items 已经有值了（原来这一行的第一条指令就是赋值，停下时看到的是没初始化的内存）。单步从 switch 那一行过来不多停一次。
    // 试过给赋值记成“没有行号”：DWARF 认，CodeView 不认（一个块的第一条没行号时沿用后面那条的）
    for bound in body.stmts.items[bound_from..] { bound.span = s.subj.span; }
    const guard: ?*hir.Expr = if (pr.guard) |g| expr(b, g, tt.bool_t) else null;
    const inner = if (guard != null) new_block(b, body_span) else body;
    inner.keeps = body.keeps;
    if (pr.body) |pb| {
        if (result != null and !ends_flow(pb)) {
            inner.stmts.push(b.al(), landing.take(b, result, pb));
        } else if (stmt(b, pb)) |x| {
            inner.stmts.push(b.al(), x);
        }
    }
    close_capture(b, inner);
    return .{ .body, .inner, .guard };
}

// .rect => |w, h|：分支只有一个值能捕获（变体装的那个），写了几个的说一声；名字正好是它的几个字段，就照拆开的写法接着查、带改法
fn one_capture(b: *Body, pr: *ast.Prong, s: Subject, variants: []u32) []ast.Capture {
    var fields = List(ast.PatField).init(b.al());
    var shown: []const u8 = "";
    if (s.ut) |u| if (variants.len == 1) {
        const t = u.variants.items[variants[0]].payload;
        if (t.data == .struct_) for c in pr.captures {
            if (c.by_ref or c.destructure or t.data.struct_.field_index(c.name) == null) continue;
            shown = fmt.alloc_print(b.al(), $"{shown}{if (shown.len == 0) "" else ", "}.{c.name}");
            fields.push(.{ .name = c.name, .span = c.span });
        }
    };
    const whole = pr.captures[0].span.to(pr.captures[pr.captures.len - 1].span);
    const apart = fields.items.len == pr.captures.len;
    const how = if (apart) fmt.alloc_print(b.al(), $"; its fields are taken apart with '|.{{ {shown} }}|'") else "";
    rep(b, "S002", whole, $"a prong has one value to capture, the one the variant holds{how}");
    if (!apart) return pr.captures[0..1];
    const new = fmt.alloc_print(b.al(), $".{{ {shown} }}");
    fix(b, fmt.alloc_print(b.al(), $"write '|{new}|'"), whole, new);
    return mem.dupe(b.al(), ast.Capture, &.{.{ .span = whole, .destructure = true, .fields = fields.items }});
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

// 一个分支匹配什么：LLVM 的 switch 收 values / errors / ranges，展开成一串 if 时用 cond
const Match = struct {
    values: RawList(i512) = .{},
    errors: RawList([]const u8) = .{},
    ranges: RawList(hir.Range) = .{},
    variants: RawList(u32) = .{},
    tuple_variants: RawList(i32) = .{}, // 元组：每个位置匹配的联合变体（没有是 -1）
    cond: ?*hir.Expr = null,
    hit: bool = false, // 编译期的 switch：这个分支对上了
};

// 正在降的一个 switch
const Lowering = struct {
    b: *Body,
    n: *ast.Node,
    s: Subject,
    et: ?*types.EnumInfo,
    is_err_set: bool, // 对接住的错误 switch
    is_str: bool,
    key: *hir.Expr, // 拿来比的：联合是标签，别的就是值
    key_t: *Type,
    ct: ?CtKey, // 被 switch 的值编译期就知道
    seen: RawList(SeenRange) = .{}, // 已经处理的值（带守卫的分支只查有没有被前面盖住，不算处理过）
    names: RawList([]const u8) = .{}, // 已经处理的错误名字、字符串
    tuple_all: bool = false, // 元组：有没有全是 _ 、不带守卫的分支（算穷尽）
    lengths: RawList(usize) = .{}, // 切片：全是 _、不带守卫的分支配的长度；longer 是带 .. 的里最短的，那么长以上的都配
    longer: ?usize = null,
    unclear: bool = false, // 有一项写错了（.fil）：它想匹配的那个不算漏，不说没处理完

    // 分支的一项：记进 m；写错的报了、不记
    fn item(self: *Lowering, xp: *const Expanded, it: *ast.Node, m: *Match) void {
        const b = self.b;
        const al = b.al();
        const tt = b.tt();
        const guarded = xp.prong.guard != null;
        const kc = self.ct ?? CtKey{};
        const errors = b.x.c.w.errors;
        defer { if (b.x.c.w.errors != errors) self.unclear = true; }
        if (self.s.tup) {
            const c = tuple_match(b, it, self.s.sty, self.s.subj, &m.tuple_variants) ?? return; // 一个模式时捕获用它
            if (self.s.sty.data == .slice) {
                if (!guarded) self.takes(it.data.anon_init);
            } else if (c.data == .bool_ and !guarded) self.tuple_all = true;
            m.cond = any_of(b, m.cond, c);
        } else if (self.is_err_set) { // error.name：按名字记，编号生成时查；会不会出现等推断完核对（errsets.bsl）
            if (it.data != .error_lit) return rep(b, "S002", it.span, $"a prong on an error names it: 'error.name'");
            const name = it.data.error_lit;
            const c = b.x.c;
            if (probing(c, name)) return probe_errors(c); // LSP 的补全：分支里的 error.探针
            c.w.note_error(name);
            if (c.w.opts.index != null)
                index_builtin(
                    c,
                    .{ .unit = c.unit, .begin = it.span.end - name.len as u32, .end = it.span.end },
                    fmt.alloc_print(al, $"error.{name}"),
                    .enum_member,
                    .{}
                );
            if (!mark_name(b, &self.names, name, it.span, fmt.alloc_print(al, $"'error.{name}'"), guarded)) return;
            m.errors.push(al, name);
            m.hit = m.hit or kc.named(name);
            m.cond = any_of(
                b,
                m.cond,
                eq_key(b, self.key, mk(b, self.s.sty, it.span, .{ .error_const = name }), it.span)
            );
        } else if (self.is_str) {
            const e = expr(b, it, self.s.sty);
            if (e.data != .str) {
                if (!is_err(e.ty))
                    rep(b, "S019", it.span, $"a switch prong needs a compile-time constant (a string literal)");
                return;
            }
            if (!mark_name(b, &self.names, e.data.str, it.span, fmt.alloc_print(al, $"\"{e.data.str}\""), guarded))
                return;
            m.hit = m.hit or kc.named(e.data.str);
            m.cond = any_of(b, m.cond, eq_key(b, self.key, e, it.span));
        } else if (it.data == .switch_range) {
            if (!self.s.sty.is_int()) return rep(b, "S002", it.span, $"an interval ('in [a..b]') works on integers");
            const r = switch_bounds(b, it, self.s.sty) ?? return;
            if (!mark_seen(b, &self.seen, r.lo, r.hi, it.span, "part of this range", guarded)) return;
            m.ranges.push(al, r);
            m.hit = m.hit or kc.in_range(r.lo, r.hi);
            const ge = mk(b, tt.bool_t, it.span, .{ .compare = .{
                .op = .ge,
                .lhs = self.key,
                .rhs = mk(b, self.key_t, it.span, .{ .int = r.lo })
            } });
            const le = mk(b, tt.bool_t, it.span, .{ .compare = .{
                .op = .le,
                .lhs = self.key,
                .rhs = mk(b, self.key_t, it.span, .{ .int = r.hi })
            } });
            m.cond = any_of(
                b,
                m.cond,
                mk(b, tt.bool_t, it.span, .{ .logical = .{ .is_and = true, .lhs = ge, .rhs = le } })
            );
        } else {
            self.value(xp, it, m, guarded);
        }
    }

    // 一个值：联合的变体、枚举的成员、整数、bool
    fn value(self: *Lowering, xp: *const Expanded, it: *ast.Node, m: *Match, guarded: bool) void {
        const b = self.b;
        const al = b.al();
        const sty = self.s.sty;
        const is_bool = sty.data == .bool_;
        var v: i512 = 0;
        var what: []const u8 = "";
        if (self.s.ut) |ut| {
            const found: ?usize = if (xp.variant != null) xp.variant
                else if (ut.choice) choice_index(b, ut, it)
                else self.variant(ut, it);
            const i = found ?? return;
            m.variants.push(al, i as u32);
            v = ut.tag.!.data.enum_.members.items[i].value as i512;
            const name = ut.variants.items[i].name;
            what = if (ut.choice) name else fmt.alloc_print(al, $"'.{name}'");
        } else {
            if (it.data == .enum_lit and sty.data == .enum_ and probing(b.x.c, it.data.enum_lit))
                probe_tags(b.x.c, sty, self.written());
            v = switch_const(b, it, sty) ?? return;
            what = if (it.data == .enum_lit) fmt.alloc_print(al, $"'.{it.data.enum_lit}'")
                else if (is_bool) (if (v == 0) "false" else "true")
                else fmt.alloc_print(al, $"{v}");
        }
        if (!mark_seen(b, &self.seen, v, v, it.span, what, guarded)) return;
        m.values.push(al, v);
        m.hit = m.hit or (self.ct ?? CtKey{}).matches(v);
        const k = if (is_bool) mk(b, b.tt().bool_t, it.span, .{ .bool_ = v != 0 })
            else mk(b, self.key_t, it.span, .{ .int = v });
        m.cond = any_of(b, m.cond, eq_key(b, self.key, k, it.span));
    }

    // LSP 的补全：别的分支已经写了的名字（不带守卫的），不再给
    fn written(self: *const Lowering) [][]const u8 {
        var out: RawList([]const u8) = .{};
        for pr in self.n.data.switch_expr.prongs {
            if (pr.guard != null) continue;
            for it in pr.items { if (it.data == .enum_lit) out.push(self.b.al(), it.data.enum_lit); }
        }
        return out.items;
    }

    fn variant(self: *Lowering, ut: *types.UnionInfo, it: *ast.Node) ?usize {
        const b = self.b;
        if (it.data is .ident bare) if (ut.variant_index(bare)) |i| { // circle => …：少了点，照有的接着查
            rep(b, "S002", it.span, $"a union's prong names a variant: '.{bare}'");
            fix(b, "add '.'", it.span, fmt.alloc_print(b.al(), $".{bare}"));
            return i;
        };
        if (it.data is .field own) if (variant_like(ut, own.name)) |i| { // Shape.Circle => …
            const name = ut.variants.items[i].name;
            rep(b, "S002", it.span, $"a union's prong names a variant: '.{name}'");
            fix(b, fmt.alloc_print(b.al(), $"write '.{name}'"), it.span, fmt.alloc_print(b.al(), $".{name}"));
            return i;
        };
        if (it.data != .enum_lit) {
            rep(b, "S002", it.span, $"a union's prong names a variant: '.name'");
            return null;
        }
        const name = it.data.enum_lit;
        if (probing(b.x.c, name)) probe_tags(b.x.c, self.s.sty, self.written());
        const i = ut.variant_index(name) ?? {
            spelling.no_variant(b, it.span, self.s.sty, name);
            return null;
        };
        member_use(b, .{ .begin = it.span.end - name.len as u32, .end = it.span.end }, self.s.sty, name, false);
        return i;
    }

    // 切片的一个分支：每个位置都是 _ 的配得上哪些长度
    fn takes(self: *Lowering, parts: []const ast.InitItem) void {
        for x in parts { if (!anything(x.value)) return; }
        if (parts.any(|x| => x.spread)) self.longer = #min(self.longer ?? parts.len, parts.len - 1)
        else self.lengths.push(self.b.al(), parts.len);
        const from = self.longer ?? return;
        var n: usize = 0;
        while (n < from and self.lengths.items.contains(n)) n += 1;
        if (n == from) self.tuple_all = true;
    }

    // 没有 else：每个值都处理到了没有（枚举、联合的每个成员；整数、bool 的每个值；字符串要有 else；错误按推断的种类，watch_errors 记一笔）
    fn exhaustive(self: *Lowering) void {
        if (self.unclear) return;
        const b = self.b;
        const at = self.n.span;
        const sty = self.s.sty;
        if (self.s.tup) {
            if (self.tuple_all) return;
            if (sty.data == .slice) rep(
                b, "S021", at,
                $"a switch on a slice needs an 'else' prong (or prongs that take every length, like '.{{}}' and '.{{ _, .. }}')"
            )
            else rep(
                b, "S021", at,
                $"a switch on a tuple needs an 'else' prong (or one of all '_'): combinations aren't checked"
            );
            self.offer_else();
        } else if (self.is_str) {
            rep(b, "S021", at, $"a switch on strings needs an 'else' prong");
            self.offer_else();
        } else if (self.is_err_set) { // 种类要等函数体都查完才推得出；认不出时在那时报“要 else”
            if (b.func != null and self.ct == null) return;
            rep(b, "S021", at, $"switch on any error needs an 'else' prong");
            self.offer_else();
        } else if (self.s.ut != null or self.et != null) {
            const members = if (self.s.ut) |ut| ut.tag.!.data.enum_.members.items else self.et.!.members.items;
            var missing = List(u8).init(b.al());
            defer missing.deinit();
            var names = List([]const u8).init(b.al());
            defer names.deinit();
            for m in members {
                var hit = false;
                for r in self.seen.items { hit = hit or (r.lo <= m.value and m.value <= r.hi); }
                if (hit) continue;
                if (missing.items.len != 0) missing.append_slice(", ");
                missing.append_slice(m.name);
                names.push(fmt.alloc_print(b.al(), $".{m.name}"));
            }
            if (missing.items.len != 0) {
                rep(
                    b, "S021", at,
                    $"switch doesn't handle {missing.items} (or add an 'else' prong; guarded prongs don't count)"
                );
                offer_prongs(b, at, fmt.alloc_print(b.al(), $"add prongs for {missing.items}"), names.items);
                self.offer_else();
            }
        } else if (!covers_all(b, self.seen.items, if (sty.data == .bool_) b.tt().int_t(1, false, false) else sty)) {
            rep(b, "S021", at, $"switch on {tname(b, sty)} needs an 'else' prong: not every value is handled");
            self.offer_else();
        }
    }

    // S021 的改法（猜的：分支里先写 #panic("todo")，人再填）：缺的几个分支各补一个，放在收尾的 } 前面——分行写的一个一行，
    // 一行写完的接在后面；上一个分支后面没写逗号的补上
    fn offer_prongs(b: *Body, at: ast.Span, title: []const u8, patterns: []const []const u8) void {
        const text = b.x.c.src().text;
        if (at.end == 0 or at.end as usize > text.len or text[at.end - 1] != '}') return;
        const close = at.end - 1;
        var last = close; // 上一个分支（或者开头的 {）完了的地方
        while (last > at.begin and ascii.is_space(text[last - 1])) last -= 1;
        const comma = if (text[last - 1] in .{ ',', '{' }) "" else ",";
        var added = List(u8).init(b.al());
        if (text[last..close].index_of_byte('\n') == null) {
            added.append_slice(comma);
            for x, i in patterns, [0..) {
                added.append_slice(fmt.alloc_print(b.al(), $"{if (i == 0) " " else ", "}{x} => #panic(\"todo\")"));
            }
            if (last == close) added.push(' '); // {} 和 { .a => 1}
            return b.x.c.guess(title, b.at(.{ .begin = last, .end = last }), added.to_owned_slice());
        }
        var bol = close;
        while (text[bol - 1] != '\n') bol -= 1;
        const indent = text[bol..close];
        for x in patterns { added.append_slice(fmt.alloc_print(b.al(), $"{indent}    {x} => #panic(\"todo\"),\n")); }
        const here = ast.Span{ .begin = bol, .end = bol };
        const prongs = added.to_owned_slice(); // 改法留着这段字
        if (comma.len == 0) return b.x.c.guess(title, b.at(here), prongs);
        b.x.c.guess_all(title, &.{
            .{ .span = b.at(.{ .begin = last, .end = last }), .text = comma },
            .{ .span = b.at(here), .text = prongs }
        });
    }

    fn offer_else(self: *const Lowering) void {
        offer_prongs(self.b, self.n.span, "add an 'else' prong", &.{"else"});
    }

    // 对错误的 switch：处理了哪些记一笔，推断完再核对。没有 else 的给一句兜底的——核对过就走不到，万一走到了停下报错，不当成不可达
    fn watch_errors(self: *Lowering, has_else: bool) ?*hir.Stmt {
        const b = self.b;
        const tt = b.tt();
        const at = self.n.span;
        const w = b.x.c.w;
        w.error_switches.push(w.a, .{
            .func = b.func.!,
            .subject = self.s.subj,
            .handled = mem.dupe(b.al(), []const u8, self.names.items),
            .has_else,
            .span = b.at(at)
        });
        if (has_else) return null;
        const why = mk(b, tt.slice(tt.u8_t(), true), at, .{
            .str = "an error outside the inferred set reached this switch"
        });
        return st(b, at, .{ .expr = intrinsic(b, tt.noreturn_t, at, .panic, &.{why}) });
    }
};

// 指着的是能分的（枚举、联合体、数）
fn pointed(t: *Type) bool {
    return t.data == .union_ or t.data == .enum_ or t.is_int() or t.data == .bool_;
}

// match f() { Ok(v) => …, Err(e) => … }、{ Some(v) => …, None => … }（Rust）：可能出错的、可空的值用 if 拆开。
// 两个分支认得出来的整个换成 if（stmt：switch 当语句）；报了是 true，分支不再查
fn if_instead(b: *Body, n: *ast.Node, sw: ast.Switch, subj: *hir.Expr, stmt: bool) bool {
    const maybe = subj.ty.data == .optional;
    if ((!maybe and subj.ty.data != .error_union) or sw.prongs.len != 2) return false;
    var there: ?Held = null;
    var missing: ?Held = null;
    for *pr in sw.prongs {
        const held = held_by(pr) ?? return false;
        if (held.there) there = held else missing = held;
    }
    const yes = there ?? return false;
    const no = missing ?? return false;
    const e = if (maybe) "" else fmt.alloc_print(b.al(), $"|{if (no.name.len == 0) "_" else no.name}| ");
    const what = if (maybe) "an optional is taken apart with 'if (x) |v| … else …'"
        else "a value that may be an error is taken apart with 'if (x) |v| … else |e| …'";
    rep(b, "S002", sw.operand.span, $"can't switch on {tname(b, subj.ty)}: {what}");
    const first = n_text(b, yes.body.span);
    const last = n_text(b, no.body.span);
    const alone = stmt and first.starts_with("if"); // if 套着 if：后面的 else 会跟了里头的
    const ends = stmt and !last.ends_with("}");
    fix(
        b, "write it with 'if'", n.span,
        fmt.alloc_print(
            b.al(),
            $"if ({n_text(b, sw.operand.span)}) |{yes.name}| {if (alone) "{ " else ""}{first}{if (alone) "; }" else ""} else {e}{last}{if (ends) ";" else ""}"
        )
    );
    return true;
}

// other => …（Rust）：最后一支是个哪儿都没有的名字——接剩下的全部，这里是 else。改法里体里用到的名字换成被 switch 的值
fn catch_all(b: *Body, sw: ast.Switch) ast.Switch {
    if (sw.prongs.len < 2) return sw;
    const pr = &sw.prongs[^1];
    if (pr.is_else or pr.items.len != 1 or pr.items[0].data != .ident or pr.captures.len != 0) return sw;
    const name = pr.items[0].data.ident;
    if (name == "_" or any_local(b, name) != null or lookup(b.x.c, name, b.at(pr.items[0].span)) != null
            or b.tt().builtin(name) != null)
        return sw;
    const body = pr.body ?? return sw;
    const operand = n_text(b, sw.operand.span);
    rep(
        b, "S001", pr.items[0].span,
        $"unknown name '{name}': the prong for everything else is 'else => …' (the value is still '{operand}')"
    );
    var text = n_text(b, body.span);
    var i: usize = 0;
    while (lexer.find_word(text, name, i)) |k| {
        text = fmt.alloc_print(b.al(), $"{text[0..k]}{operand}{text[k + name.len ..]}");
        i = k + operand.len;
    }
    const whole = pr.items[0].span.to(body.span);
    fix(b, "write 'else'", whole, fmt.alloc_print(b.al(), $"else => {text}"));
    const prongs = mem.dupe(b.al(), ast.Prong, sw.prongs);
    const blank = mem.create(b.al(), ast.Node);
    blank.* = .{ .span = body.span, .data = .error_node };
    prongs[^1] = .{ .is_else = true, .body = blank, .span = pr.span };
    return .{ .operand = sw.operand, .prongs, .label = sw.label };
}

// 照 Rust 写的一个分支：Ok(v)、Some(v)、.some => |v|（there），Err(e)、None、null、_、else；别的是 null
const Held = struct { there: bool, name: []const u8, body: *ast.Node };

fn held_by(pr: *const ast.Prong) ?Held {
    const body = pr.body ?? return null;
    if (pr.guard != null or pr.captures.len > 1) return null;
    var name = if (pr.captures.len == 1) pr.captures[0].name else "";
    if (pr.is_else) return .{ .there = false, .name, .body };
    if (pr.items.len != 1) return null;
    var item = pr.items[0];
    if (item.data is .call c) {
        if (c.args.len != 1 or c.args[0].data != .ident) return null;
        name = c.args[0].data.ident;
        item = c.callee;
    }
    const word = switch (item.data) {
        .ident, .enum_lit => |x| x,
        .field => |f| f.name,
        .null_lit => "null",
        else => return null
    };
    if (word in .{ "Ok", "ok", "Some", "some", "Just" })
        return .{ .there = true, .name = if (name.len == 0) "_" else name, .body };
    if (word in .{ "Err", "err", "None", "none", "Nothing", "nil", "null", "_" })
        return .{ .there = false, .name, .body };
    return null;
}

// [5]u8、*[5]u8
fn byte_array(t: *const Type) bool {
    const inner = if (t.data == .pointer and !t.data.pointer.many) t.data.pointer.elem else t;
    return inner.data == .array and inner.data.array.elem.data is .int i and i.bits == 8;
}

// 被 switch 的值能不能分；不能的报了，类型换成 error
fn switchable(b: *Body, sw: ast.Switch, subj0: *hir.Expr) Subject {
    // 能改的 []u8 也按文字分（分支里写的 "…" 是只读的）：先当成 []const u8 看
    const text = b.tt().slice(b.tt().u8_t(), true);
    const subj = if (types.is_string(subj0.ty)) coerce(b, subj0, text) else subj0;
    const sty = subj.ty;
    const ut: ?*types.UnionInfo = if (sty.data == .union_) sty.data.union_ else null;
    // switch (.{ a, b })、switch (args)：元组、切片上逐个元素匹配
    const tup = sty.data == .struct_ and sty.data.struct_.shape == .tuple
        or sty.data == .slice and !types.is_string(sty);
    const at = sw.operand.span;
    var s = Subject{ .subj, .sty, .ut, .tup, .usable = true };
    if (sty.data == .enum_ and sty.data.enum_.flags) { // 值是成员的组合，不是一个成员
        const ms = sty.data.enum_.members.items;
        rep(
            b, "S002", at,
            $"can't switch on flags ({tname(b, sty)} is a set of members); test them with '.{if (ms.len > 0) ms[0].name else "name"}'"
        );
        s.usable = false;
        s.sty = b.tt().error_t;
    } else if (ut == null
            and !sty.is_int()
            and sty.data != .enum_
            and sty.data != .bool_
            and sty.data != .error_set
            and !types.is_string(sty)
            and !tup) {
        if (sty.data == .pointer and !sty.data.pointer.many and pointed(sty.data.pointer.elem)) {
            rep(b, "S002", at, $"can't switch on {tname(b, sty)}: switch on what it points to, with '.*'");
            const end = b.at(at).end;
            b.x.c.fix("add '.*'", .{ .unit = b.x.c.unit, .begin = end, .end = end }, ".*");
        } else if (!is_err(sty))
            rep(
                b, "S002", at,
                $"can't switch on {tname(b, sty)} (switch takes integers, enums, unions, errors, strings, bool, and tuples and slices of them){if (sty.data == .optional) "; an optional is taken apart with 'if (x) |v| … else …'" else if (byte_array(sty)) "; for its bytes as text slice it: '[0..]'" else ""}"
            );
        s.usable = false;
    }
    if (s.usable) return s;
    for pr in sw.prongs { // LSP 的占位实例里猜的类型参数：分支里的 .名字 照样着色（暂定）
        for it in pr.items {
            if (it.data != .enum_lit) continue;
            if (name_span_at_end(b, it.span, it.data.enum_lit)) |x|
                index_guessed_member(b, x, s.sty, it.data.enum_lit, .enum_member);
        }
    }
    return s;
}

// switch 当语句（result 为空），或者当值（每个给值的分支把值赋给 result，类型怎么定看 value）。
// 有守卫、按字符串或者元组分支时按顺序展开成一串 if（每个分支的匹配条件 + 守卫，命中的跑完跳出），不然是 LLVM 的 switch
pub fn switch_lower(b: *Body, n: *ast.Node, sw0: ast.Switch, result: ?*hir.Local, value: Landing) ?*hir.Stmt {
    var sw = sw0;
    const tt = b.tt();
    const w = b.x.c.w;
    b.runtime_depth += 1;
    defer b.runtime_depth -= 1;
    const outer = new_block(b, n.span);
    outer.keeps = result != null;
    b.push_scope();
    defer b.pop_scope();
    var subj = check(b, sw.operand, null);
    if (subj.ty.data == .meta) return type_switch(b, n, sw, subj, result, value);
    if (subj.ty.data == .untyped_int) subj = coerce(b, subj, tt.int_t(64, true, false));
    if (if_instead(b, n, sw, subj, result == null)) return null;
    sw = catch_all(b, sw);
    var s = switchable(b, sw, subj);
    if (s.tup) sw = names_in_pattern(b, sw);
    const ut = s.ut;
    var guarded_any = false;
    for pr in sw.prongs { guarded_any = guarded_any or pr.guard != null; }
    // 被 switch 的值编译期就知道（builtin.os、#type_kind(T)、常量）：分支的项照常查（重复、穷尽），体只查走到的那个，
    // 别的不查也不生成（同 Zig，同编译期就知道条件的 if）。带标签的（运行时再分派）、有守卫的、按元组分的照常
    const ct: ?CtKey = if (s.usable and sw.label.len == 0 and !guarded_any and !s.tup) ct_key(b, subj, ut) else null;
    // 带标签的 switch（sw: switch (x) { … continue :sw y; … }，syntax.md 第 7 节，同 Zig 0.14）：被 switch 的值放进隐藏的变量，
    // 整个包在一个循环里；continue :sw y 把 y 写进去再分派一次，分支走完跳出循环
    var dispatch_loop: ?*hir.While = null;
    if (sw.label.len != 0) {
        b.forget_assigned(n); // 同循环：跳回来时可能已经赋过
        for pr in sw.prongs {
            for c in pr.captures {
                if (c.by_ref)
                    rep(
                        b, "S002", c.span,
                        $"a labeled switch dispatches on its own copy of the value: capture by value ('|x|')"
                    );
            }
        }
        const cur = hidden_local(b, "__dispatch", s.sty, sw.operand.span);
        cur.is_mut = true;
        outer.stmts.push(b.al(), var_stmt(b, sw.operand.span, cur, subj));
        subj = local_ref(b, cur, sw.operand.span);
        dispatch_loop = new_while(b);
        b.loops.push(b.al(), .{ .label = sw.label, .w = dispatch_loop, .dispatch = cur });
    }
    // 只算一次（联合的捕获要从它取载荷，有守卫的、按字符串和元组分的逐项比）；编译期的 switch 不分派，只有联合要
    const chain = guarded_any or types.is_string(s.sty) or s.tup;
    if (s.usable and (ct == null or ut != null) and (ut != null or chain or !is_place(subj)))
        subj = steady(b, subj, outer, "__subject");
    s.subj = subj;
    const key_t = if (ut) |u| u.tag.! else s.sty;
    var lo = Lowering{
        .b, .n, .s, .ct, .key_t,
        .et = if (s.sty.data == .enum_) s.sty.data.enum_ else null,
        .is_err_set = s.sty.data == .error_set,
        .is_str = types.is_string(s.sty),
        .key = if (ut != null) mk_at(b, key_t, subj.span, .{ .tag_of = subj }) else subj,
    };
    const once = new_while(b); // 展开时：命中的分支跑完 break 出这个块
    once.once = true;
    const chain_body = new_block(b, n.span);
    chain_body.keeps = outer.keeps;
    var ct_prongs: RawList(CtProng) = .{};
    defer ct_prongs.deinit(b.al());
    var cases: RawList(hir.SwitchCase) = .{};
    var otherwise: ?*hir.Stmt = null;
    var otherwise_hint: hir.Hint = .none;
    var has_else = false;
    var landing = value;
    var sides: RawList([]const ChoiceFact) = .{}; // 走得到 switch 后面的那几支，走到末尾时各知道什么
    const prongs = expand_prongs(b, sw, ut);
    var group_mark: usize = 0;
    for *xp, pi in prongs, [0..) {
        const pr = &xp.prong;
        if (xp.group >= 0 and (pi == 0 or prongs[pi - 1].group != xp.group)) group_mark = w.diags.items.len;
        // 一组（同一个体按变体展开的几个）报的同样的错只留一处
        defer if (xp.group >= 0 and (pi + 1 == prongs.len or prongs[pi + 1].group != xp.group)) w.dedupe(group_mark);
        if (pr.is_else) {
            if (has_else) rep(b, "S003", pr.span, $"a switch has only one 'else' prong");
            if (pr.guard) |g| rep(b, "S002", g.span, $"the 'else' prong can't have a guard");
            has_else = true;
        }
        var m = Match{};
        if (s.usable) {
            for it in pr.items { lo.item(xp, it, &m); }
        }
        if (ct != null) { // 编译期的 switch：知道走哪个以后再查体（else 要等别的都没对上）
            ct_prongs.push(b.al(), .{ .pi, .hit = m.hit, .variants = m.variants.items });
            continue;
        }
        const body_span = if (pr.body) |x| x.span else pr.span;
        const hint = branch_hint(b, pr.body); // 分支体第一句的 #branch_hint：整数的 switch 生成时出权重，按一串 if 比的换算到条件上
        const pb = prong_body(b, pr, s, m.variants.items, m.tuple_variants.items, result, &landing);
        if (!diverges(st(b, body_span, .{ .block = pb.inner }))) sides.push(b.al(), b.known_after(b.facts.items.len));
        if (chain) {
            // 分支自己返回了的不补 break：补了就看不出每条路都返回（S014）
            if (!terminates(st(b, body_span, .{ .block = pb.inner })))
                pb.inner.stmts.push(b.al(), st(b, pr.span, .{ .break_ = .{ .target = once } }));
            if (pb.guard) |g|
                pb.body.stmts.push(
                    b.al(),
                    st(b, pr.guard.!.span, .{ .if_ = .{
                        .cond = g,
                        .then = st(b, body_span, .{ .block = pb.inner }),
                        .otherwise = null
                    } })
                );
        }
        const body = st(b, body_span, .{ .block = pb.body });
        if (pr.is_else) {
            otherwise = body; // 展开时 else 放到最后
            otherwise_hint = hint;
        } else if (!chain) {
            cases.push(b.al(), .{
                .values = m.values.items,
                .errors = m.errors.items,
                .ranges = m.ranges.items,
                .body,
                .hint
            });
        } else if (m.cond) |c| {
            chain_body.stmts.push(
                b.al(),
                st(b, pr.span, .{ .if_ = .{
                    .cond = hinted(b, c, hint, .none, pr.span),
                    .then = body,
                    .otherwise = null
                } })
            );
        }
    }
    const ct_then: ?*hir.Stmt = if (ct != null) ct_prong(b, prongs, ct_prongs.items, s, result, &landing) else null;
    if (ct != null) sides.push(b.al(), b.known_after(b.facts.items.len));
    if (dispatch_loop != null and b.loops.items[^1].used_break) sides.clear(); // break :sw 从半路出来的
    b.keep_common(b.facts.items.len, sides.items);
    if (result) |r| {
        landing.settle(b, r);
    }
    if (s.usable and !has_else) lo.exhaustive();
    if (s.usable and lo.is_err_set and ct == null and b.func != null)
        otherwise = lo.watch_errors(has_else) ?? otherwise;
    if (ct != null) { // 编译期的 switch：同编译期的 if，包在 if (true) 里（走到的那支走不下去时后面的不查，见 push_stmts）
        const then = ct_then ?? st(b, n.span, .unreachable_); // 没有对上的分支：不穷尽，上面报过
        if (n.data is .switch_expr said and said.prongs.all(|p| => if (p.body) |x| leaves(x) else false))
            outer.stmts.push(b.al(), then) // 每支都写着离开
        else outer.stmts.push(
            b.al(),
            st(b, n.span, .{ .if_ = .{
                .cond = mk(b, tt.bool_t, n.span, .{ .bool_ = true }),
                .then,
                .otherwise = null
            } })
        );
        return st(b, n.span, .{ .block = outer });
    }
    var dispatch = st(b, n.span, .{ .switch_ = .{
        .subject = lo.key,
        .cases = cases.to_owned_slice(b.al()),
        .otherwise,
        .otherwise_hint,
        .labeled = dispatch_loop,
        .threaded = dispatch_loop != null and b.loops.items[^1].hops >= 4
    } });
    if (chain) { // 没有 else 时前面的分支盖住了全部的值（检查过）：走到最后是 bug
        chain_body.stmts.push(b.al(), otherwise ?? st(b, n.span, .unreachable_));
        once.body = st(b, n.span, .{ .block = chain_body });
        dispatch = st(b, n.span, .{ .while_ = once });
    }
    if (dispatch_loop) |dl| {
        const body = new_block(b, n.span);
        body.keeps = outer.keeps;
        body.stmts.push(b.al(), dispatch);
        // 分支走完：出去。每个分支都 continue、return 了的走不到这里，也别写上：写了就看不出后面到不了（S014）
        if (!diverges(dispatch)) body.stmts.push(b.al(), st(b, n.span, .{ .break_ = .{ .target = dl } }));
        dl.body = st(b, n.span, .{ .block = body });
        dispatch = st(b, n.span, .{ .while_ = dl });
        b.loops.pop();
    }
    outer.stmts.push(b.al(), dispatch);
    return st(b, n.span, .{ .block = outer });
}

// switch (T) { i32 => …, []const u8, String => …, else => … }：按类型分，编译期就挑好走哪支（同一串 if (T == i32) … else if …），
// 别的不查也不生成。每一项是个类型；没有对上的、又没写 else 报错
fn type_switch(
    b: *Body, n: *ast.Node, sw: ast.Switch, subj: *hir.Expr, result: ?*hir.Local, value: Landing
) ?*hir.Stmt {
    const k = ct_known(subj);
    const of: ?*Type = if (k.data == .type_value) k.data.type_value else null;
    var landing = value;
    const prongs = mem.alloc(b.al(), Expanded, sw.prongs.len);
    var cps = RawList(CtProng){};
    defer cps.deinit(b.al());
    var seen = RawList(*Type){};
    defer seen.deinit(b.al());
    var found = false;
    for *pr, i in sw.prongs, [0..) {
        prongs[i] = .{ .prong = pr.* };
        for c in pr.captures {
            rep(b, "S002", c.span, $"a switch on a type has nothing to capture: the prong knows the type already");
        }
        if (pr.guard) |g| rep(b, "S002", g.span, $"a switch on a type is settled when compiling: no guards");
        var hit = false;
        for it in pr.items {
            const t = resolve_type(b.ctx(), it);
            if (is_err(t)) { found = true; continue; } // 报过了
            if (seen.items.contains(t))
                rep(b, "S003", it.span, $"{tname(b, t)} is already handled by an earlier prong");
            seen.push(b.al(), t);
            hit = hit or t == of;
        }
        found = found or hit or pr.is_else;
        cps.push(b.al(), .{ .pi = i, .hit, .variants = &.{} });
    }
    const facts = Subject{ .subj, .sty = subj.ty, .ut = null, .usable = false, .tup = false };
    const then = if (of == null) null else ct_prong(b, prongs, cps.items, facts, result, &landing);
    if (of) |t| { if (!found) rep(b, "S021", n.span, $"no prong for {tname(b, t)}: add it, or an 'else'"); }
    if (result) |r| landing.settle(b, r);
    return st(b, n.span, .{ .if_ = .{
        .cond = mk(b, b.tt().bool_t, n.span, .{ .bool_ = true }),
        .then = then ?? st(b, n.span, .unreachable_),
        .otherwise = null
    } });
}

// 编译期的 switch 走到的分支：第一个对上的，都没对上是 else。只查它的体（不算运行时的分支：同编译期的 if，里面能改 comptime var），
// 别的分支的体同不查的那支（inline 展开的几个共用一个体：走到的那个体不再跳过、一个体只跳过一次）。没有对上的是 null
fn ct_prong(
    b: *Body, prongs: []Expanded, cps: []CtProng, facts: Subject, result: ?*hir.Local, landing: *Landing
) ?*hir.Stmt {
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
        const caps = prongs[cp.pi].prong.captures;
        // 当值的 switch、类型已经定了、体是一个式子（.float => .float）：照那个类型试查，写成 .名字 的成员才认得
        var as_value: ?*Type = null;
        if (result) |res| {
            if (landing.ty != null and caps.len == 0 and body.data != .block) as_value = res.ty;
        }
        if (as_value) |want| shadow_typed(b, body, want) else shadow(b, body, true, caps, &.{}); // 捕获也登记上（LSP 的着色、跳转）
    }
    const t = taken ?? return null;
    const pr = &prongs[cps[t].pi].prong;
    _ = branch_hint(b, pr.body); // 认下体里的 #branch_hint（查体时不报放错了地方）
    b.runtime_depth -= 1;
    const pb = prong_body(b, pr, facts, cps[t].variants, &.{}, result, landing);
    b.runtime_depth += 1;
    return st(b, if (pr.body) |x| x.span else pr.span, .{ .block = pb.body });
}

// 有捕获的联合分支按各自的载荷类型检查。显式分支沿用源码节点，else 只补尚未覆盖的变体。
const Expanded = struct { prong: ast.Prong, group: i32 = -1, variant: ?usize = null };

// 变体 name 是第几个；大小写不一样的也算（别的语言里写 Circle，这里是 circle）
fn variant_like(u: *types.UnionInfo, name: []const u8) ?usize {
    if (u.variant_index(name)) |i| return i;
    for *v, i in u.variants.items, [0..) { if (ascii.eql_ignore_case(v.name, name)) return i; }
    return null;
}

// Shape.Circle { r } => …、Rect { w, h: tall } => …（Rust 的写法）：说这里怎么写、带改法，给照这样改好的分支接着查
fn held_in_braces(b: *Body, pr: ast.Prong, u: *types.UnionInfo) ast.Prong {
    const item = pr.items[0];
    const lit = item.data.typed_init;
    const said = switch (lit.ty.data) { .ident, .enum_lit => |n| n, .field => |f| f.name, else => return pr };
    const name = u.variants.items[variant_like(u, said) ?? return pr].name;
    var fields = List(ast.PatField).init(b.al());
    var shown: []const u8 = "";
    for *x in lit.items {
        const held = if (x.value.data is .ident n) n else return pr;
        const field = if (x.name.len != 0) x.name else held;
        const renamed = held != field;
        const sub = if (renamed) mem.create(b.al(), ast.Capture) else null;
        if (sub) |s| s.* = .{ .name = held, .span = x.value.span, .quiet = true };
        fields.push(.{ .name = field, .span = x.value.span, .sub });
        shown = fmt.alloc_print(
            b.al(),
            $"{shown}{if (shown.len == 0) "" else ", "}.{field}{if (renamed) " = " else ""}{if (renamed) held else ""}"
        );
    }
    if (fields.items.len == 0) return pr;
    const new = fmt.alloc_print(b.al(), $".{name} => |.{{ {shown} }}|");
    rep(
        b, "S002", item.span,
        $"a union's prong names a variant, and what it holds is taken apart after the '=>': '{new} …'"
    );
    if (pr.body) |body| b.x.c.fix(
        fmt.alloc_print(b.al(), $"write '{new}'"),
        .{ .unit = b.x.c.unit, .begin = b.at(item.span).begin, .end = b.at(body.span).begin },
        fmt.alloc_print(b.al(), $"{new} ")
    );
    return named_variant(
        b, pr, name, .{ .span = item.span, .destructure = true, .fields = fields.items, .quiet = true }
    );
}

// 分支 pr 改成 .name => |held| 的样子
fn named_variant(b: *Body, pr: ast.Prong, name: []const u8, held: ast.Capture) ast.Prong {
    const lit = mem.create(b.al(), ast.Node);
    lit.* = .{ .span = pr.items[0].span, .data = .{ .enum_lit = name } };
    var out = pr;
    out.items = mem.dupe(b.al(), *ast.Node, &.{lit});
    out.captures = mem.dupe(b.al(), ast.Capture, &.{held});
    return out;
}

// circle(r) => …（Rust、Swift 里取变体装的值的写法）：说这里怎么写、带改法，给照这样改好的分支接着查，不再说没有 r 这个名字
fn held_in_parens(b: *Body, pr: ast.Prong, u: *types.UnionInfo) ast.Prong {
    if (pr.items.len != 1 or pr.captures.len != 0) return pr;
    const item = pr.items[0];
    if (item.data == .typed_init) return held_in_braces(b, pr, u);
    const c = if (item.data is .call x) x else return pr;
    const name = switch (c.callee.data) { .ident, .enum_lit => |n| n, .field => |f| f.name, else => return pr };
    if (u.variant_index(name) == null) return pr;
    const held = if (c.args.len == 1 and c.args[0].data is .ident n) n else "v";
    rep(
        b, "S002", item.span,
        $"a union's prong names a variant, and a name for what it holds comes after the '=>': '.{name} => |{held}| …'"
    );
    if (pr.body) |body| b.x.c.fix(
        fmt.alloc_print(b.al(), $"write '.{name} => |{held}|'"),
        .{ .unit = b.x.c.unit, .begin = b.at(item.span).begin, .end = b.at(body.span).begin },
        fmt.alloc_print(b.al(), $".{name} => |{held}| ")
    );
    const lit = mem.create(b.al(), ast.Node);
    lit.* = .{ .span = item.span, .data = .{ .enum_lit = name } };
    var out = pr;
    out.items = mem.dupe(b.al(), *ast.Node, &.{lit});
    out.captures = mem.dupe(b.al(), ast.Capture, &.{.{ .name = held, .span = item.span, .quiet = true }});
    return out;
}

fn expand_prongs(b: *Body, sw: ast.Switch, ut: ?*types.UnionInfo) []Expanded {
    var out = List(Expanded).init(b.al());
    for pr, gi in sw.prongs, [0..) {
        if (ut == null or pr.captures.len == 0 or pr.items.len == 1) {
            out.push(.{ .prong = if (ut) |u| held_in_parens(b, pr, u) else pr });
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
                const idx = if (u.choice) choice_index(b, u, item)
                    else if (item.data == .enum_lit) u.variant_index(item.data.enum_lit)
                    else null;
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
    return number_compare(b, .eq, key, v, span);
}

fn any_of(b: *Body, a: ?*hir.Expr, x: *hir.Expr) *hir.Expr {
    const l = a ?? return x;
    return mk_at(b, b.tt().bool_t, x.span, .{ .logical = .{ .is_and = false, .lhs = l, .rhs = x } });
}

fn tuple_or_slice(t: *const Type) []const u8 { return if (t.data == .slice) "slice" else "tuple"; }

fn anything(p: *const ast.Node) bool { return p.data is .ident name and name == "_"; }

// .{ "put", k, v } => …（Rust、C#、Python 把名字写在模式里）：这里模式只说配什么，名字写在捕获里。说怎么写、带改法，
// 照改好的接着查。写的是认得的名字（常量）的不管
fn names_in_pattern(b: *Body, sw: ast.Switch) ast.Switch {
    var prongs: ?[]ast.Prong = null;
    for *pr, k in sw.prongs, [0..) {
        if (pr.captures.len != 0 or pr.items.len != 1 or pr.items[0].data != .anon_init) continue;
        const parts = pr.items[0].data.anon_init;
        const named: Fn(ast.InitItem) bool = |x| => {
            const name = if (x.value.data is .ident y) y else return false;
            return name != "_"
                and (x.spread or any_local(b, name) == null and lookup(b.x.c, name, b.at(x.value.span)) == null);
        };
        if (!parts.any(named)) continue;
        const items = mem.dupe(b.al(), ast.InitItem, parts);
        const fields = mem.alloc(b.al(), ast.PatField, parts.len);
        var pattern = List(u8).init(b.al());
        var capture = List(u8).init(b.al());
        for *x, *f, i in items, fields, [0..) {
            const taken = named(x.*);
            const name: []const u8 = if (taken) x.value.data.ident else "_";
            const sub = mem.create(b.al(), ast.Capture);
            sub.* = .{ .name, .span = x.value.span };
            f.* = .{ .span = x.value.span, .sub };
            const comma = if (i == 0) "" else ", ";
            pattern.print($"{comma}{if (x.spread) ".." else if (taken) "_" else n_text(b, x.value.span)}");
            capture.print($"{comma}{name}");
            if (!taken) continue;
            const any = mem.create(b.al(), ast.Node);
            any.* = .{ .span = x.value.span, .data = .{ .ident = "_" } };
            x.value = any;
        }
        const at = pr.items[0].span;
        const text = fmt.alloc_print(b.al(), $".{{ {pattern.items} }} => |.{{ {capture.items} }}|");
        rep(b, "S001", at, $"a pattern says what to match, and the names go in the capture: '{text}'");
        const arrow = n_text(b, .{ .begin = at.end, .end = (pr.body ?? continue).span.begin });
        if (arrow.index_of("=>")) |k2| if (pr.guard == null)
            fix(b, "name them in the capture", .{ .begin = at.begin, .end = at.end + k2 as u32 + 2 }, text);
        const out = prongs ?? mem.dupe(b.al(), ast.Prong, sw.prongs);
        prongs = out;
        const item = mem.create(b.al(), ast.Node);
        item.* = .{ .span = at, .data = .{ .anon_init = items } };
        out[k].items = mem.dupe(b.al(), *ast.Node, &.{item});
        out[k].captures = mem.dupe(b.al(), ast.Capture, &.{.{
            .span = at,
            .destructure = true,
            .positional = true,
            .fields
        }});
    }
    return .{ .operand = sw.operand, .prongs = prongs ?? sw.prongs, .label = sw.label };
}

// 切片 subj 的第 i 个；from_end 是从末尾数（1 是最后一个）。长度查过了，不再查下标
fn slice_part(b: *Body, subj: *hir.Expr, i: usize, from_end: bool, span: ast.Span) *hir.Expr {
    const n = mk(b, b.tt().usize_t(), span, .{ .int = i as i512 });
    const at = if (!from_end) n else mk(b, b.tt().usize_t(), span, .{ .binary = .{
        .op = .sub_wrap, .lhs = mk(b, b.tt().usize_t(), span, .{ .len = subj }), .rhs = n
    } });
    return mk(b, subj.ty.data.slice.elem, span, .{ .index = .{ .base = subj, .index = at, .checked = false } });
}

// 元组、切片上 switch 的一个分支 .{ p0, p1, … }（syntax.md 第 7 节）：每个位置是 _（不加条件）、联合的变体 / 枚举成员（.name）、
// 编译期的常量、整数的区间；切片的还能有一个 ..（剩下的几个，零个也行）。条件 and 起来（全是 _ 时是 true，切片的先比长度）。
// variants 的第 i 个是第 i 个位置匹配的变体（捕获拿它的载荷），没有是 -1。写错了报、返回 null
fn tuple_match(b: *Body, item: *ast.Node, tup: *Type, subj: *hir.Expr, variants: *RawList(i32)) ?*hir.Expr {
    const tt = b.tt();
    const list = tup.data == .slice;
    const parts: []const ast.InitItem = if (item.data is .anon_init x) x else &.{};
    const rest = parts.index_where(|x| => x.spread);
    const nf = if (list) parts.len else tup.data.struct_.fields.items.len;
    const shaped = item.data == .anon_init
        and !parts.any(|x| => x.name.len != 0)
        and (if (list) parts.count_where(|x| => x.spread) <= 1 else rest == null and parts.len == nf);
    if (!shaped) {
        if (list) rep(
            b, "S002", item.span,
            $"a prong on a slice is '.{{ p0, p1, … }}', one pattern per element ('_' matches anything, one '..' stands for any number of them)"
        )
        else rep(
            b, "S002", item.span,
            $"a prong on a tuple of {nf} is '.{{ p0, p1, … }}', one pattern per element ('_' matches anything)"
        );
        return null;
    }
    variants.items = variants.items[0..0];
    for _ in [0..nf) { variants.push(b.al(), -1); }
    var all: ?*hir.Expr = null;
    if (list and !(rest != null and nf == 1)) {
        const n = mk(b, tt.usize_t(), item.span, .{ .int = (if (rest == null) nf else nf - 1) as i512 });
        all = mk(b, tt.bool_t, item.span, .{ .compare = .{
            .op = if (rest == null) .eq else .ge, .lhs = mk(b, tt.usize_t(), item.span, .{ .len = subj }), .rhs = n
        } });
    }
    for x, i in parts, [0..) {
        const p = x.value;
        if (anything(p)) continue;
        const elem = if (list) slice_part(
            b, subj, if (rest != null and i > rest) nf - i else i, rest != null and i > rest, p.span
        )
            else mk(b, tup.data.struct_.fields.items[i].ty, p.span, .{ .field = .{ .base = subj, .index = i as u32 } });
        const cond = part_match(b, p, elem, &variants.items[i]) ?? return null;
        all = if (all) |a| mk(b, tt.bool_t, item.span, .{ .logical = .{ .is_and = true, .lhs = a, .rhs = cond } })
            else cond;
    }
    return all ?? mk(b, tt.bool_t, item.span, .{ .bool_ = true });
}

// 一个位置上的模式 p 对不对得上 elem
fn part_match(b: *Body, p: *ast.Node, elem: *hir.Expr, variant: *i32) ?*hir.Expr {
    const tt = b.tt();
    const et = elem.ty;
    if (et.data is .union_ u) {
        const k: ?usize = if (p.data == .enum_lit) u.variant_index(p.data.enum_lit) else null;
        if (k == null) {
            if (p.data == .enum_lit) spelling.no_variant(b, p.span, et, p.data.enum_lit)
            else rep(b, "S002", p.span, $"a union's position names a variant: '.name' (or '_')");
            return null;
        }
        variant.* = k as i32;
        member_use(
            b,
            .{ .begin = p.span.end - p.data.enum_lit.len as u32, .end = p.span.end },
            et,
            p.data.enum_lit,
            false
        );
        const tag = u.tag.!;
        const tv = mk(b, tag, p.span, .{ .int = tag.data.enum_.members.items[k].value as i512 });
        return mk(b, tt.bool_t, p.span, .{ .compare = .{
            .op = .eq,
            .lhs = mk(b, tag, p.span, .{ .tag_of = elem }),
            .rhs = tv
        } });
    }
    if (p.data == .switch_range) {
        if (!(et.is_int() or et.data == .enum_)) {
            rep(b, "S002", p.span, $"an interval ('in [a..b]') works on integers known at compile time");
            return null;
        }
        const bounds = switch_bounds(b, p, et) ?? return null;
        const lo = mk(b, et, p.span, .{ .int = bounds.lo });
        const hi = mk(b, et, p.span, .{ .int = bounds.hi });
        const ge = mk(b, tt.bool_t, p.span, .{ .compare = .{ .op = .ge, .lhs = elem, .rhs = lo } });
        const le = mk(b, tt.bool_t, p.span, .{ .compare = .{
            .op = .le,
            .lhs = mk(b, et, p.span, elem.data),
            .rhs = hi
        } });
        return mk(b, tt.bool_t, p.span, .{ .logical = .{ .is_and = true, .lhs = ge, .rhs = le } });
    }
    const v = ct_known(expr(b, p, et));
    if (is_err(v.ty)) return null;
    if (!is_constant(v)) {
        rep(b, "S019", p.span, $"a switch prong needs a compile-time constant (or '_')");
        return null;
    }
    return number_compare(b, .eq, elem, v, p.span);
}

// 元组、切片上 switch 的捕获 |.{ x, _ }|：按位置拿，匹配了变体的位置是它的载荷（没有载荷的是那个元素），.. 的位置是那一段切片，
// 别的是那个元素
fn tuple_capture(
    b: *Body, c: *ast.Capture, item: *const ast.Node, tup: *Type, subj: *hir.Expr, variants: []const i32
) *hir.Expr {
    if (c.by_ref) {
        rep(b, "S002", c.span, $"'|*x|' doesn't work on a {tuple_or_slice(tup)}'s switch; capture by value");
        return error_expr(b, c.span);
    }
    var ts = List(*Type).init(b.al());
    defer ts.deinit();
    var vs = List(*hir.Expr).init(b.al());
    const parts: []const ast.InitItem = if (item.data is .anon_init x) x else &.{};
    const rest = parts.index_where(|x| => x.spread);
    for i in [0..if (tup.data == .slice) variants.len else tup.data.struct_.fields.items.len) {
        var elem: *hir.Expr = undefined;
        if (tup.data != .slice)
            elem = mk(b, tup.data.struct_.fields.items[i].ty, c.span, .{ .field = .{
                .base = subj,
                .index = i as u32
            } })
        else if (rest != null and i == rest) {
            const usize_t = b.tt().usize_t();
            elem = mk(b, tup, c.span, .{ .slice = .{
                .base = subj, .lo = mk(b, usize_t, c.span, .{ .int = i as i512 }),
                .hi = mk(b, usize_t, c.span, .{ .binary = .{
                    .op = .sub_wrap, .lhs = mk(b, usize_t, c.span, .{ .len = subj }),
                    .rhs = mk(b, usize_t, c.span, .{ .int = (variants.len - i - 1) as i512 })
                } })
            } });
        } else {
            const late = rest != null and i > rest;
            elem = slice_part(b, subj, if (late) variants.len - i else i, late, c.span);
        }
        const k: i32 = if (i < variants.len) variants[i] else -1;
        if (k >= 0) {
            const pt = elem.ty.data.union_.variants.items[k as usize].payload;
            if (pt.data != .void_)
                elem = mk(b, pt, c.span, .{ .payload = .{ .base = elem, .variant = k as u32, .checked = false } });
        }
        ts.push(elem.ty);
        vs.push(elem);
    }
    return mk(b, b.tt().tuple(ts.items), c.span, .{ .struct_init = vs.to_owned_slice() });
}

fn mark_seen(
    b: *Body, seen: *RawList(SeenRange), lo: i512, hi: i512, span: ast.Span, what: []const u8, guarded: bool
) bool {
    for r in seen.items {
        if (!(hi < r.lo) and !(r.hi < lo)) {
            rep(b, "S003", span, $"{what} is already handled");
            return false;
        }
    }
    if (!guarded) seen.push(b.al(), .{ .lo, .hi });
    return true;
}

fn mark_name(
    b: *Body, seen: *RawList([]const u8), name: []const u8, span: ast.Span, what: []const u8, guarded: bool
) bool {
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

// 是 else 按变体展开出来的（expand_prongs 给的那一项没有自己的位置，记的是整个分支）
fn from_else(pr: *const ast.Prong) bool {
    return pr.is_else
        or pr.items.len == 1 and pr.items[0].span.begin == pr.span.begin and pr.items[0].span.end == pr.span.end;
}

// 一个分支的捕获拿到的东西：变体的载荷（几个变体的要是同一个类型）；不对时报错、给出过错的值
fn capture_payload(
    b: *Body, c: *ast.Capture, ut: ?*types.UnionInfo, usable: bool, variants: []u32, subj: *hir.Expr, is_else: bool
) *hir.Expr {
    const u = ut;
    if (u == null) {
        if (usable) rep(
            b, "S002", c.span,
            $"only a union's variant carries a value to capture; here the value is the one switched on, '{b.x.c.span_text(subj.span)}'"
        );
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
        // 泛型里给任意的联合写的 else => |x|：碰到不带值的，x 就是个 void（同 if (r) |v|），#TypeOf(x) == void 分得出来
        if (is_else and !c.by_ref and in_instance(b)) return mk(b, b.tt().void_t, c.span, .undef);
        const how = if (!is_else) ""
            else fmt.alloc_print(
                b.al(),
                $": 'else => |{c.name}|' takes what each of the other variants holds; for the whole value, name it before the switch ('const x = …; switch (x) {{ … else => x }}')"
            );
        rep(b, "S002", c.span, $"'.{u.variants.items[variants[0]].name}' carries no value{how}");
        return error_expr(b, c.span);
    }
    const v = mk(b, pt, c.span, .{ .payload = .{ .base = subj, .variant = variants[0], .checked = false } });
    return if (c.by_ref) addr_of(b, v, c.span) else v;
}
