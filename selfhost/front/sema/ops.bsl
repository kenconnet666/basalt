//*
运算符的重载（syntax.md 第 6 节）：类型里写 operator 函数，
用到运算符就是调它；挑重载先找每个实参的类型都一模一样的，再找都能不丢信息落过去的；只写了 == / < 时推出别的比较；
元组和编译器造的结构体的 == 逐个元素比。
*//

import std.core.mem;
import std.core.fmt;
import std.core.collections.{List, RawList, Set};
import std.core.text.ascii;
import basalt.syntax.ast;
import basalt.syntax.lexer.{Tok, tok_text};
import .hir;
import .types;

// t 的重载（names 里有一个写了的才算；没写运算符的枚举照普通的算）；不是具名类型给 null
pub fn op_type(t: *Type, names: []const []const u8) ?*Type {
    const nd = t.named() ?? return null;
    if (t.data == .enum_) {
        for n in names {
            if (nd.ops.contains(n)) return t;
        }
        return null;
    }
    return t;
}

fn ptr_to(p: *const Type, t: *const Type) bool {
    return p.data == .pointer and !p.data.pointer.many and p.data.pointer.elem == t;
}

// 能不丢信息落过去（试着落一次，报的错退回去）
fn converts(b: *Body, e: *hir.Expr, to: *Type) bool {
    if (e.ty == to) return true;
    const w = b.x.c.w;
    const m = w.mark();
    const c = coerce(b, e, to);
    const ok = w.errors == m.errors and w.diags.items.len == m.diags and !is_err(c.ty);
    w.rewind(m);
    return ok;
}

// 在 t 的重载里按实参挑：先找每个实参的类型都一模一样的（参数是 *T、实参是 T 也算，自动取地址），再找都能不丢信息落过去的
fn pick_op(b: *Body, t: *Type, name: []const u8, args: []const *hir.Expr, at: ast.Span) ?*hir.Function {
    const fs = t.named().!.ops.get_ptr(name) ?? return null;
    var best: ?*hir.Function = null;
    var best_score: usize = 0;
    for f in fs.items {
        const sc = match_score(b, f, args) ?? continue;
        if (best == null or sc > best_score) {
            best = f;
            best_score = sc;
        }
    }
    if (best) |f| return f;
    const nd = t.named().!;
    for f in nd.generic_ops.items { // 再找泛型的（b: Mat(C, $K)）
        if (f.name != name or !generic_fits(b, f, nd.unit, t, args)) continue;
        return instance_of(b, f, nd.unit, t, args, at);
    }
    return null;
}

// f 收得下这些实参时合不合：一模一样的一个记 4（参数是 *T、实参是 T 也算，自动取地址）；别的都要能不丢信息落过去，不然是 null。
// 挑重载按它从大到小，一样多的按写的先后。只读的、可写的两种 operator[]（self: *const T 给值，self: *T 给指针）写在一起时：
// 改得了的用可写的，改不了的用只读的——可写的那种还留着（记 1），只有它时好说清为什么用不了
fn match_score(b: *Body, f: *hir.Function, args: []const *hir.Expr) ?usize {
    const sig = f.ty ?? return null;
    const ps = sig.data.function.params;
    if (ps.len != args.len) return null;
    var n: usize = 0;
    for a, i in args, [0..) {
        if (ps[i] == a.ty) {
            n += 4;
        } else if (ptr_to(ps[i], a.ty)) {
            const changes = !ps[i].data.pointer.is_const;
            n += if (is_place(a) and is_mutable(a)) (if (changes) 4 else 3) else if (changes) 1 else 4;
        } else if (!converts(b, a, ps[i])) {
            return null;
        }
    }
    return n;
}

// 模块里写的、import 进来的运算符（syntax.md 第 6.4 节）：在这个模块的 ops 里按实参挑——先找普通的（都要能落过去，一模一样的实参多的先），
// 再找泛型的（按实参推得出、收得下的，挑中了才展开：展开有副作用，不能试了再退回去）。挑中的经过哪条 import 就记那条用过
fn free_op(b: *Body, name: []const u8, args: []const *hir.Expr, at: ast.Span) ?*hir.Function {
    const c = b.x.c;
    if (find_free_op(b, c, name, args, at)) |f| return f;
    const unit = c.w.prog.math_ops;
    if (unit == no_unit or unit == c.unit) return null;
    return find_free_op(b, &c.w.mods[unit], name, args, at);
}

fn find_free_op(b: *Body, c: *Checker, name: []const u8, args: []const *hir.Expr, at: ast.Span) ?*hir.Function {
    const list = c.ops.get_ptr(name) ?? return null;
    var cands: RawList(OpCand) = .{};
    defer cands.deinit(b.al());
    for i in list.items { gather_ops(c.w, c, i, null, &cands, 0); }
    var best: ?OpCand = null;
    var best_score: usize = 0;
    for cd in cands.items { // 普通的：一模一样的实参多的先
        const s = cd.sym;
        if (s.generic) continue;
        resolve(c, s);
        const sc = match_score(b, s.func ?? continue, args) ?? continue;
        if (best == null or sc > best_score) {
            best = cd;
            best_score = sc;
        }
    }
    if (best) |cd| {
        if (cd.via) |v| v.used = true;
        return cd.sym.func;
    }
    for cd in cands.items { // 再找泛型的
        if (!cd.sym.generic) continue;
        const d = cd.sym.decl.!.data.fn_decl;
        if (!generic_fits(b, d, cd.sym.owner, null, args)) continue;
        const f = instance_of(b, d, cd.sym.owner, null, args, at) ?? continue;
        if (cd.via) |v| v.used = true;
        return f;
    }
    return null;
}

const OpCand = struct { sym: *Symbol, via: ?*Symbol };

// 自己模块的都算；import 进来的是那个模块 pub 的（再经它的 pub import 转出的也算）
fn gather_ops(w: *World, m: *Checker, i: u32, via: ?*Symbol, out: *RawList(OpCand), depth: u32) void {
    const s = &m.symbols.items[i];
    if (via != null and !s.is_pub) return;
    switch (s.kind) {
        .fn_ => out.push(w.a, .{ .sym = s, .via }),
        .alias => {
            if (s.unit == no_unit or depth >= 8) return;
            const t = &w.mods[s.unit];
            const l = t.ops.get_ptr(s.member) ?? return;
            for j in l.items { gather_ops(w, t, j, via ?? s, out, depth + 1); }
        },
        else => {},
    }
}

// 泛型的候选收不收得下这些实参：按实参推出类型变量（都要推得出），参数的类型照它们定下来、实参能落过去；不造实例
fn generic_fits(b: *Body, f: *ast.FnDecl, unit: u32, owner: ?*Type, args: []const *hir.Expr) bool {
    const w = b.x.c.w;
    if (f.params.len != args.len) return false;
    const a = b.al();
    var vars: RawList([]const u8) = .{};
    defer vars.deinit(a);
    for p in f.params {
        if (compile_time_param(p)) return false; // 编译期的参数没法从运算符的两边得到
        infer_vars(p.ty, &vars, a);
    }
    const env = mem.create(a, hir.Env);
    env.* = .{};
    if (owner) |t| if (t.named().!.env) |te| env.add(a, te);
    for p, i in f.params, [0..) { infer(b, p.ty, args[i].ty, env, vars.items); }
    for v in vars.items {
        if (!env.contains(v)) return false;
    }
    const tpl = Ctx{ .c = &w.mods[unit], .owner, .env };
    const m = w.mark();
    var ok = true;
    for p, i in f.params, [0..) {
        if (!ok) break;
        const pt = resolve_type(tpl, p.ty);
        ok = !is_err(pt) and (pt == args[i].ty or ptr_to(pt, args[i].ty) or converts(b, args[i], pt));
    }
    ok = ok and w.errors == m.errors;
    w.rewind(m);
    return ok;
}

// 挑中的泛型候选按实参展开（同调泛型函数：签名、体里的错照常报，指到这里）
fn instantiate(b: *Body, s: *Symbol, args: []const *hir.Expr, at: ast.Span) ?*hir.Function {
    return instance_of(b, s.decl.!.data.fn_decl, s.owner, null, args, at);
}

fn instance_of(
    b: *Body, f: *ast.FnDecl, unit: u32, owner: ?*Type, args: []const *hir.Expr, at: ast.Span
) ?*hir.Function {
    const np = f.params.len;
    const al = b.al();
    const fixed = mem.alloc(al, ?hir.Value, np);
    const checked = mem.alloc(al, ?*hir.Expr, np);
    const lams = mem.alloc(al, ?*ast.Node, np);
    for k in [0..np) {
        fixed[k] = null;
        checked[k] = args[k];
        lams[k] = null;
    }
    return fn_instance(b, &b.x.c.w.mods[unit], f, owner, fixed, checked, lams, at);
}

// n 个参数的重载里，第 i 个参数收得了 arg（.{ … }、.名字、.make(…)、null）的类型；收得了的不止一种时是 null
fn only_param(b: *Body, arg: *const ast.Node, t: *Type, name: []const u8, n: usize, i: usize) ?*Type {
    const fs = t.named().!.ops.get_ptr(name) ?? return null;
    var r: ?*Type = null;
    var near: ?*Type = null; // 都收不了时：now + .from_mins(15) 的名字写错了，照它查才说得出 Duration 里叫什么
    var vague = false;
    for f in fs.items {
        const sig = f.ty ?? continue;
        if (sig.data.function.params.len != n) continue;
        const p = sig.data.function.params[i];
        if (p == r) continue;
        if (!may_land(b, arg, p)) {
            if (p == t or p == near or p.named() == null) continue;
            vague = near != null;
            near = p;
            continue;
        }
        if (r != null) return null;
        r = p;
    }
    return r ?? (if (vague or !made_by_name(arg)) null else near ?? (if (one_kind(fs.items, t, n, i)) t else null));
}

// 第 i 个参数都是 t 自己
fn one_kind(fs: []const *hir.Function, t: *Type, n: usize, i: usize) bool {
    return fs.all(|f| => if (f.ty) |sig| sig.data.function.params.len != n or sig.data.function.params[i] == t
        else true);
}

fn may_land(b: *Body, arg: *const ast.Node, t: *Type) bool {
    return switch (arg.data) {
        .null_lit => t.data == .optional,
        .call => |c| method_of(b.x.c.w, t, c.callee.data.enum_lit) != null,
        else => !t.is_numeric() and t.data != .bool_,
    };
}

// 要有类型才查得了的写法：.{ … }、.name、.make(…)（now + .from_ms(5)）、null，隔着 try、catch 的也算（== try .parse(s)）
pub fn needs_type(n: *const ast.Node) bool {
    return switch (n.data) {
        .anon_init, .enum_lit, .null_lit => true,
        .try_expr => |v| made_by_name(v),
        .catch_expr => |c| made_by_name(c.lhs),
        else => made_by_name(n),
    };
}

// .parse(s)：照要的类型去找的函数
pub fn made_by_name(n: *const ast.Node) bool { return n.data == .call and n.data.call.callee.data == .enum_lit; }

fn op_operand(b: *Body, n: *ast.Node, t: *Type, name: []const u8, nargs: usize, i: usize) *hir.Expr {
    const want = if (needs_type(n)) only_param(b, n, t, name, nargs, i) else null;
    if (want != null) return expr(b, n, want);
    // 这个运算符一份都没有：右边的 .from_secs(5) 当成同一个类型的，接着说的才是没有这个运算符
    return check(b, n, if (needs_type(n) and !t.named().!.ops.contains(name)) t else null);
}

fn call_op(b: *Body, f: *hir.Function, args: []const *hir.Expr, span: ast.Span) *hir.Expr {
    const sig = f.ty.!.data.function;
    const xs = mem.alloc(b.al(), *hir.Expr, args.len);
    for a, i in args, [0..) {
        const p = sig.params[i];
        var x: *hir.Expr = undefined;
        const owner = f.owner;
        if (ptr_to(p, a.ty) or (owner != null and ptr_to(p, owner) and a.ty.data == .pointer)) {
            x = self_value(b, a, p, owner ?? a.ty, n_span(b, a), f.display) ?? return error_expr(b, span);
        } else {
            x = coerce(b, a, p);
        }
        if (is_err(x.ty)) return error_expr(b, span);
        xs[i] = x;
    }
    return mk(b, sig.ret, span, .{ .call = .{ .callee = f, .args = xs } });
}

/// 自己包里的类型：声明上面加一行 @derive(.eq)，已经有 @derive 的并进去
pub fn derive_fix(b: *Body, t: *Type, what: []const u8) void {
    const nd = t.named() ?? return;
    const units = b.x.c.w.prog.units.items;
    if (nd.env != null
            or nd.unit >= units.len
            or units[nd.unit].is_c
            or units[nd.unit].lazy
            or units[nd.unit].prefix.starts_with("std"))
        return; // 用户自己包里的才改；报的地方可以在 std 的实例里（HashMap 要键能散列）
    const title = fmt.alloc_print(b.al(), $"add '@derive({what})' to {nd.display}");
    const text = units[nd.unit].text;
    for a in nd.attrs {
        if (a.name != "derive") continue;
        const at = a.span.begin + "@derive(".len as u32;
        if (!text[a.span.begin as usize ..].starts_with("@derive(")) return;
        return b.x.c.fix(title, .{ .unit = nd.unit, .begin = at, .end = at }, fmt.alloc_print(b.al(), $"{what}, "));
    }
    var line = nd.name_span.begin as usize;
    while (line > 0 and text[line - 1] != '\n') line -= 1;
    var at = line;
    while (at < text.len and text[at] == ' ') at += 1;
    const head = text[at .. nd.name_span.begin as usize];
    if (head not in .{ "const ", "pub const " }) return; // 前面还有别的（一行里几个声明、匿名的）
    b.x.c.fix(
        title, .{ .unit = nd.unit, .begin = at as u32, .end = at as u32 },
        fmt.alloc_print(b.al(), $"@derive({what})\n{text[line..at]}")
    );
}

// 写了的那几份右边收什么：" (it takes Length)"；泛型的、签名没定的说不出，是空的
fn takes_there(b: *Body, t: *Type, name: []const u8) []const u8 {
    const all = t.named().!.ops.get_ptr(name) ?? return "";
    var out: []const u8 = "";
    var said: Set([]const u8) = .{};
    defer said.deinit(b.al());
    for f in all.items {
        const sig = f.ty ?? return "";
        const ps = sig.data.function.params;
        if (ps.len != 2) return "";
        const mine = if (ps[1] == t) ps[0] else ps[1]; // 写在右边那个类型上的
        const shown = tname(b, if (ps[0] == t) ps[1] else mine);
        if (said.put(b.al(), shown)) out = fmt.alloc_print(b.al(), $"{out}{if (out.len == 0) "" else " or "}{shown}"); // z * k 和 k * z 是一回事
    }
    return if (out.len == 0 or out.len > 80) "" else fmt.alloc_print(b.al(), $" (it takes {out})");
}

// 库里的类型和 other 比不了：它有个方法正好给出那种类型的，说那个（diag.why(e).words() == "…"）
fn said_by(b: *Body, t: *Type, other: ?*hir.Expr) []const u8 {
    const want = tname(b, (other ?? return "").ty);
    const nd = t.named().!;
    for e in nd.methods {
        const f = e.value.decl;
        const ret = f.ret ?? continue;
        if (!f.is_pub or f.params.len != 1 or f.params[0].name != "self") continue;
        const home = &b.x.c.w.mods[nd.unit];
        if (home.span_text(home.at(ret.span)) == want)
            return fmt.alloc_print(b.al(), $": compare what '.{e.key}()' gives, {want}");
    }
    return "";
}

// timeout > 500：时长和数比，说写成时长
fn other_length(b: *Body, t: *Type, rhs: *ast.Node, x: *hir.Expr) []const u8 {
    if (t.named().!.display != "Duration") return "";
    const number = if (x.ty == t) rhs.span else n_span(b, x);
    return fmt.alloc_print(b.al(), $": a length of time is '.from_ms({n_text(b, number)})', '.from_secs(…)'");
}

// 没有这个重载时的报错：整个运算符都没写、写了但收不了这个类型
pub fn no_op(b: *Body, t: *Type, name: []const u8, at: ast.Span, other: ?*hir.Expr) *hir.Expr {
    const display = t.named().!.display;
    if (other != null and other.ty.data is .optional inner and inner == t) { // last < today，last 是 ?Date
        const op = name[8..];
        const can = if (op[0] in .{ '<', '>', '=', '!' }) "compare" else "work out";
        rep(
            b, "S002", at,
            $"can't {can} {tname(b, other.ty)} with '{op}': it may be null, say what to use then, '({b.x.c.span_text(other.span)} ?? …)'"
        );
    } else if (t.named().!.ops.contains(name) and other != null) {
        rep(b, "S012", at, $"{display} has no '{name}' taking {tname(b, other.ty)}{takes_there(b, t, name)}");
    } else if (name == "operator==" or name == "operator!=") {
        const why = withheld(b, t, "eq");
        if (why.len != 0) {
            rep(b, "S012", at, $"{display} has no '{name}': {why}");
            return error_expr(b, at);
        }
        if (b.x.c.w.mods[t.named().!.unit].external()) { // 别人的类型：添不了
            rep(b, "S012", at, $"{display} has no '{name}'{said_by(b, t, other)}");
            return error_expr(b, at);
        }
        rep(b, "S012", at, $"{display} has no '{name}'; add '@derive(.eq)' or write 'operator=='");
        derive_fix(b, t, ".eq");
    } else if (name == "operator<" or name == "operator>" or name == "operator<=" or name == "operator>=") {
        const why = withheld(b, t, "order");
        if (why.len != 0) {
            rep(b, "S012", at, $"{display} has no '{name}': {why}");
            return error_expr(b, at);
        }
        rep(b, "S012", at, $"{display} has no '{name}'; add '@derive(.order)' or write 'operator<'");
        derive_fix(b, t, ".order");
    } else if (name.len == 10 and name[9] in .{ '|', '%' } and t.named().!.ops.contains(name[0..9])) {
        // elapsed -| limit：饱和、绕回的是给整数的；这个类型自己的 - 怎么算由它定（Duration 的本来就减到零为止）
        const plain = name[8..9];
        rep(
            b, "S012", at,
            $"{display} has no '{name}', only '{name[0..9]}': write '{plain}' (it decides itself what happens at the ends)"
        );
        const whole = b.at(at);
        const text = b.x.c.w.prog.units.items[whole.unit].text[whole.begin..whole.end];
        if (text == name[8..]) b.x.c.fix(fmt.alloc_print(b.al(), $"write '{plain}'"), whole, plain);
    } else {
        // 自己的类型照什么样子写；别的包里的写不进去
        const how = if (other) |o| (if (is_err(o.ty) or t.named().!.unit != b.x.c.unit) "" else fmt.alloc_print(
            b.al(),
            $": write it inside, 'fn {name}(a: {display}, b: {if (o.ty.data == .untyped_int) "i32" else if (o.ty.data == .untyped_float) "f32" else tname(b, o.ty)}) {display} {{ … }}'"
        )) else "";
        rep(b, "S012", at, $"{display} has no '{name}'{how}");
    }
    return error_expr(b, at);
}

// 先查两边的类型和显式导入，保留原有 DSL 对数学符号的定义。
pub fn overloaded_binary(
    b: *Body, name: []const u8, x: *hir.Expr, y: *hir.Expr, span: ast.Span, op_span: ast.Span
) ?*hir.Expr {
    const lt = op_type(x.ty, &.{name});
    if (lt != null) {
        if (pick_op(b, lt, name, &.{ x, y }, op_span)) |f| return call_op(b, f, &.{ x, y }, span);
    }
    const rt = op_type(y.ty, &.{name});
    if (rt != null) {
        if (pick_op(b, rt, name, &.{ x, y }, op_span)) |f| {
            const p1 = f.ty.!.data.function.params[1];
            if (p1 == rt or ptr_to(p1, rt)) return call_op(b, f, &.{ x, y }, span);
        }
    }
    if (free_op(b, name, &.{ x, y }, op_span)) |f| return call_op(b, f, &.{ x, y }, span);
    return null;
}

// a op b 的重载：先在左边的类型里找；左边是基本类型（或者左边的类型没有收这两个的）时到右边的类型里找（2 * v，不自动交换两边）。
// y 为空时按左边的重载查右边
pub fn op_binary(
    b: *Body, name: []const u8, x0: *hir.Expr, rhs: ?*ast.Node, y0: ?*hir.Expr, span: ast.Span, op_span: ast.Span
) *hir.Expr {
    const lt = op_type(x0.ty, &.{name});
    const given = y0 ?? (if (lt != null) op_operand(b, rhs.!, lt, name, 2, 1) else check(b, rhs.!, null));
    if (is_err(given.ty)) return error_expr(b, span);
    const x = watched(b, span, x0, "left");
    const y = watched(b, span, given, "right");
    if (overloaded_binary(b, name, x, y, span, op_span)) |result| return result;
    if (flags_enum(x.ty) and x.ty == y.ty) {
        const op: ?hir.BinOp = if (name == "operator∪") .bor
            else if (name == "operator∩") .band
            else if (name == "operator⊕") .bxor
            else null;
        if (op != null) return mk(b, x.ty, span, .{ .binary = .{ .op = op, .lhs = x, .rhs = y } });
    }
    if (name == "operator∈" or name == "operator∉") {
        return symbol_membership(b, x, y, name == "operator∉", span, op_span);
    }
    if (name == "operator<>" and x.ty.named() == null and y.ty.named() == null) { // a <> b：别的语言里的不等于
        rep(b, "S012", op_span, $"'<>' isn't 'not equal' here: write '!='");
        return error_expr(b, span);
    }
    if (name == "operator**" and (x.ty.data == .array or types.is_string(x.ty))) { // Zig 的 [_]u8{0} ** 4、"ab" ** 3
        if (rhs is *ast.Node r and no_repeat(b, x, r, span, op_span)) return error_expr(b, span);
        if (types.is_string(x.ty)) rep(
            b, "S012", op_span,
            $"nothing repeats text here: a row of one character is '$\"{{\"\":=<20}}\"' ('<{{n}}' when the width is a variable), a piece of text is 's.repeat(a, n)'"
        ) else rep(
            b, "S012", op_span,
            $"nothing repeats an array here: the same value everywhere is '#splat([n]T, x)' ('#zero([n]T)' for zeros); a pattern goes in with a loop, 'for *x, i in &a, [0..) {{ x.* = pattern[i % pattern.len]; }}'"
        );
        return error_expr(b, span);
    }
    if (symbol_op(name[8..])) {
        rep(
            b, "S012", op_span,
            $"no '{name}' takes {tname(b, x.ty)} and {tname(b, y.ty)}: write one in either type, or import a module's ('import m.{{{name}}}')"
        );
        return error_expr(b, span);
    }
    if (lt == null and op_type(y.ty, &.{name}) == null) {
        rep(b, "S002", op_span, $"can't use '{name[8..]}' on {tname(b, x.ty)} and {tname(b, y.ty)}");
        return error_expr(b, span);
    }
    const owner = lt ?? y.ty;
    if (literal_side(b, owner, name, x, y, rhs, op_span)) return error_expr(b, span);
    return no_op(b, owner, name, op_span, if (lt != null) y else x);
}

// 一边是还没有类型的字面量，运算符其实有：参数是什么类型都收的（b: $B）要它带着类型；数写在左边的（1.5 * v）挪到右边就行
fn literal_side(
    b: *Body, owner: *Type, name: []const u8, x: *hir.Expr, y: *hir.Expr, rhs: ?*ast.Node, at: ast.Span
) bool {
    const nd = owner.named() ?? return false;
    const right = y.ty.is_untyped();
    if (!nd.ops.contains(name) or !right and !x.ty.is_untyped()) return false;
    const sign = name[8..];
    const ty: []const u8 = if ((if (right) y else x).ty.data == .untyped_float) "f64" else "i32";
    if (right) {
        if (!nd.generic_ops.items.any(|f| => f.name == name)) return false;
        const text = if (rhs) |r| n_text(b, r.span) else "3";
        rep(
            b, "S026", at,
            $"{nd.display}'s '{name}' takes any type on the right, so a literal has to say which: '{sign} {text} as {ty}' (or write one more, '{name}(a: Self, b: {ty})', and plain numbers work)"
        );
        if (rhs) |r| {
            const end = ast.Span{ .begin = r.span.end, .end = r.span.end };
            b.x.c.fix(
                fmt.alloc_print(b.al(), $"write '{text} as {ty}'"), b.at(end), fmt.alloc_print(b.al(), $" as {ty}")
            );
        }
        return true;
    }
    if (sign not in .{ "*", "+" } or pick_op(b, owner, name, &.{ y, x }, at) == null) return false;
    rep(
        b, "S012", at,
        $"{nd.display} takes the number on its right: turn it around, '{n_text(b, n_span(b, y))} {sign} {n_text(b, n_span(b, x))}', or write '{name}(a: {ty}, b: Self)' too"
    );
    return true;
}

// 只写了返回 bool 的 == / < 时推出别的比较：!= 是 !(==)，> 是 < 两边换，<= 是 !(两边换的 <)，>= 是 !(<)。
// 两边换时先按从左到右存进临时变量（变量、常量本身不用存），求值顺序照旧
// std.core.collections.slice 里的泛型函数（逐个元素的比较、哈希要循环，写在 std 里）；没读进来（没有 std）是 null
pub fn slice_helper(b: *Body, name: []const u8, args: []const *hir.Expr, span: ast.Span) ?*hir.Expr {
    const s = std_decl(b.x.c.w, "std.core.collections.slice", name) ?? return null;
    const f = instantiate(b, s, args, span) ?? return null;
    return call_op(b, f, args, span);
}

// y0：右边已经查过的
pub fn op_compare(
    b: *Body, k: Tok, x0: *hir.Expr, rhs: *ast.Node, y0: ?*hir.Expr, span: ast.Span, op_span: ast.Span
) *hir.Expr {
    const tt = b.tt();
    const name = fmt.alloc_print(b.al(), $"operator{tok_text(k)}");
    const lt = op_type(x0.ty, &.{ name, "operator==", "operator<" });
    if (lt == null or lt.named().!.ops.contains(name)) return op_binary(b, name, x0, rhs, y0, span, op_span);
    const t = lt;
    const ne = k == .bang_eq;
    const base: []const u8 = if (ne) "operator==" else if (k == .eq_eq) "" else "operator<";
    if (base.len == 0 or !t.named().!.ops.contains(base)) return no_op(b, t, name, op_span, y0 ?? check(b, rhs, t));
    var x = x0;
    var y = y0 ?? op_operand(b, rhs, t, base, 2, 1);
    if (is_err(y.ty)) return error_expr(b, span);
    x = watched(b, span, x, "left");
    y = watched(b, span, y, "right");
    const swap = k == .gt or k == .lt_eq;
    const negate = ne or k == .lt_eq or k == .gt_eq;
    const pre = new_block(b, span);
    if (swap) { // 两边都先算好
        x = hoist_op(b, x, pre);
        y = hoist_op(b, y, pre);
        const z = x;
        x = y;
        y = z;
    }
    const f = pick_op(b, t, base, &.{ x, y }, op_span);
    if (f == null or f.ty.!.data.function.ret.data != .bool_) {
        if (f != null) {
            rep(
                b, "S012", op_span,
                $"'{tok_text(k)}' is derived only from an '{base}' that returns bool; write '{name}'"
            );
        } else {
            rep(
                b, "S012", op_span,
                $"can't compare {tname(b, x0.ty)} with {tname(b, (if (x0.ty == x.ty) y else x).ty)}{takes_there(b, t, base)}{other_length(b, t, rhs, x0)}"
            );
        }
        return error_expr(b, span);
    }
    var r = call_op(b, f, &.{ x, y }, span);
    if (is_err(r.ty)) return r;
    if (negate) r = mk(b, tt.bool_t, span, .{ .unary = .{ .op = .not, .operand = r } });
    return with_pre(b, pre, r, span);
}

fn hoist_op(b: *Body, e: *hir.Expr, pre: *hir.Block) *hir.Expr {
    if (e.data == .local
            or e.data == .global
            or e.ty.is_untyped()
            or e.data == .int
            or e.data == .float
            or e.data == .float_bits)
        return e;
    const at = n_span(b, e);
    const l = hidden_local(b, "__op", e.ty, at);
    pre.stmts.push(b.al(), var_stmt(b, at, l, e));
    return local_ref(b, l, at);
}

// -a、~a
pub fn op_unary(b: *Body, name: []const u8, t: *Type, e: *hir.Expr, span: ast.Span) *hir.Expr {
    if (pick_op(b, t, name, &.{e}, span)) |f| return call_op(b, f, &.{e}, span);
    rep(b, "S012", span, $"{t.named().!.display} has no '{name}' with one parameter");
    return error_expr(b, span);
}

/// 结构体有个叫 items 的切片字段（List、RawList 这样的）
pub fn items_field(t: *const Type) bool {
    if (t.data != .struct_) return false;
    const si = t.data.struct_;
    const i = si.field_index("items") ?? return false;
    return si.fields.items[i].ty.data == .slice;
}

/// 元素放在哪个字段里：items（List 这样的）、list（process.Args）……一看就是装元素的名字、是切片；不是装元素的给 null
pub fn elements_field(t0: *const Type) ?[]const u8 {
    const t = if (t0.data == .pointer and !t0.data.pointer.many) t0.data.pointer.elem else t0; // 指着列表的：取字段照样这么写
    if (t.data != .struct_) return null;
    for name in ([_][]const u8{ "items", "list", "entries", "elements", "values", "rows" }) {
        const i = t.data.struct_.field_index(name) ?? continue;
        if (t.data.struct_.fields.items[i].ty.data == .slice) return name;
    }
    return null;
}

// 这个类型不能这么下标：说它该怎么写
fn no_index(b: *Body, t: *Type, n: *ast.Node, ix: ast.IndexExpr) void {
    const nt = t.named().!;
    if (t.data == .struct_ and t.data.struct_.structural()) { // 元组：t[0] 写成 t.0（同一格的类型编译时就要知道，所以不是下标）
        const at = if (ix.index.data == .int_lit) ix.index.data.int_lit else "0";
        rep(
            b, "S002", n.span,
            $"a tuple's elements are taken with '.{at}', not '[…]' (or unpack it: 'const .{{ a, b }} = …')"
        );
        if (ix.index.data == .int_lit and ix.more.len == 0) {
            const whole = b.at(n.span);
            const base = b.at(ix.base.span);
            const new = fmt.alloc_print(b.al(), $".{at}");
            b.x.c.fix(
                fmt.alloc_print(b.al(), $"write '{new}'"),
                .{ .unit = whole.unit, .begin = base.end, .end = whole.end },
                new
            );
        }
    } else if (nt.ops.contains("operator[]")) {
        var by: []const u8 = ""; // 收什么：一个下标的那几份
        for f in nt.ops.get_ptr("operator[]").!.items {
            const ps = (f.ty ?? continue).data.function.params;
            if (ps.len == 2 and by.len == 0) by = fmt.alloc_print(b.al(), $": it's indexed by {tname(b, ps[1])}");
        }
        rep(b, "S012", n.span, $"{nt.display} has no 'operator[]' taking these indices{by}");
    } else if (elements_field(t)) |in| { // List：下标写在它的 items 上
        rep(b, "S002", n.span, $"can't index {nt.display} itself: its elements are in '.{in}', write '.{in}[i]'");
        const at = b.at(ix.base.span);
        const new = fmt.alloc_print(b.al(), $".{in}");
        b.x.c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), .{ .unit = at.unit, .begin = at.end, .end = at.end }, new);
    } else if (nt.methods.contains("get")) { // HashMap：查用 get、放用 put
        const end = b.at(n.span);
        const after = b.x.c.w.prog.units.items[end.unit].text[end.end..].trim_start();
        const adds = after.len > 1 and after[1] == '=' and after[0] in .{ '+', '-', '*', '/', '|' };
        const store = if (adds and nt.methods.contains("get_or_put"))
            ", change one in place with '.get_or_put(a, key, 0).* += …' (it starts at 0 when there's none)"
            else if (nt.methods.contains("put")) ", store one with '.put(a, key, value)'"
            else "";
        rep(
            b, "S002", n.span,
            $"can't index {nt.display}: look a key up with '.get(key)'{store} (it has no 'operator[]')"
        );
        map_index_fix(b, n, ix, types.made_name(t));
    } else if (nt.methods.contains("next")) { // line.split(",")[0]
        rep(
            b, "S002", n.span,
            $"can't index {nt.display}: it gives its items one at a time, in order; take the next one with '.next()' (null after the last), or gather them all first: 'seq.of(it).collect(a)' (import std.core.seq)"
        );
    } else {
        rep(
            b, "S002", n.span,
            $"can't index {nt.display} (only arrays, slices, [*]T and types with 'operator[]'){field_names(b, t)}"
        );
    }
}

// pair[0]：字段不多的结构体说有哪几个
fn field_names(b: *Body, t: *Type) []const u8 {
    const fields = if (t.data == .struct_) t.data.struct_.fields.items else return "";
    if (fields.len == 0 or fields.len > 4) return "";
    var out: []const u8 = "";
    for f in fields { out = fmt.alloc_print(b.al(), $"{out}{if (out.len == 0) "" else ", "}'.{f.name}'"); }
    return fmt.alloc_print(b.al(), $": it has {out}");
}

// m[k] = v; → m.put(a, k, v);，m[k] += 1; → m.get_or_put(a, k, 0).* += 1;（值是数的），取值的 m[k] → m.get(k).!（猜的：没有时停下来）
fn map_index_fix(b: *Body, n: *ast.Node, ix: ast.IndexExpr, shown: []const u8) void {
    if (!shown.starts_with("HashMap(") and !shown.starts_with("ArrayHashMap(")) return;
    const c = b.x.c;
    const at = b.at(n.span);
    const text = c.w.prog.units.items[at.unit].text;
    const m = c.span_text(b.at(ix.base.span));
    const key = text[ix.base.span.end + 1 .. at.end - 1].trim();
    const rest = text[at.end..];
    const after = rest.trim_start();
    const op = after[0 .. after.index_of("=") ?? 0];
    const sets = op.len < 3 and after.len > op.len + 1 and after[op.len + 1] != '=' and op not in .{ "!", "<", ">" }
        and (op.len != 0 or after.starts_with("="));
    if (!sets)
        return c.guess(
            fmt.alloc_print(b.al(), $"write '{m}.get({key}).!'"), at, fmt.alloc_print(b.al(), $"{m}.get({key}).!")
        );
    const a = visible_allocator(b, mem_allocator(c.w) ?? return) ?? return;
    if (op.len != 0) { // += 这些：先有一个 0
        const value = shown[0 .. shown.len - 1];
        const last = value[(value.last_index_of(", ") ?? return) + 2 ..];
        if (last.len < 2 or last[0] not in .{ 'u', 'i', 'f' } or !ascii.is_digit(last[^1])) return;
        const new = fmt.alloc_print(b.al(), $"{m}.get_or_put({a}, {key}, 0).*");
        return c.fix(fmt.alloc_print(b.al(), $"write '{new}'"), at, new);
    }
    // 到这一句的末尾：里面有文字的不猜（可能带分号）
    const end = rest.index_of(";") ?? return;
    const value = rest[rest.index_of("=").! + 1 .. end].trim();
    if (value.count("\"") % 2 != 0 or (value.contains("{") and value.contains("\n"))) return;
    const new = fmt.alloc_print(b.al(), $"{m}.put({a}, {key}, {value})");
    c.fix(
        fmt.alloc_print(b.al(), $"write '{new}'"),
        .{ .unit = at.unit, .begin = at.begin, .end = at.end + end as u32 },
        new
    );
}

// a[i] / g[x, y]：operator[]，返回指针时解一层（能赋值、取地址）
pub fn op_index(b: *Body, t: *Type, base: *hir.Expr, n: *ast.Node, ix: ast.IndexExpr) *hir.Expr {
    var args = List(*hir.Expr).init(b.al());
    defer args.deinit();
    args.push(base);
    const nargs = 2 + ix.more.len;
    // xs[^1]（List）：说下标写在 .items 上，不说“^n 只在下标里”
    const from_end = ix.index.data == .unary and ix.index.data.unary.op == .caret;
    if (from_end and !t.named().!.ops.contains("operator[]")) {
        no_index(b, t, n, ix);
        return error_expr(b, n.span);
    }
    args.push(op_operand(b, ix.index, t, "operator[]", nargs, 1));
    for m, i in ix.more, [0..) { args.push(op_operand(b, m, t, "operator[]", nargs, i + 2)); }
    for x in args.items {
        if (is_err(x.ty)) return error_expr(b, n.span);
    }
    const f = pick_op(b, t, "operator[]", args.items, n.span);
    if (f == null) {
        no_index(b, t, n, ix);
        return error_expr(b, n.span);
    }
    const r = call_op(b, f, args.items, n.span);
    if (r.ty.data == .pointer and !r.ty.data.pointer.many)
        return mk(b, r.ty.data.pointer.elem, n.span, .{ .deref = r });
    return r;
}

/// 切片、取下标碰上可能是错误、可能没有的：words()[1..]、maybe()[0]。先拿出里面的；别的类型是 null
pub fn wrapped(b: *Body, node: *const ast.Node, t: *const Type) ?[]const u8 {
    if (t.data != .error_union and t.data != .optional) return null;
    const written = n_text(b, node.span);
    return if (t.data == .error_union) fmt.alloc_print(
        b.al(), $": it may be an error, take the value out first, '(try {written})[…]'"
    )
        else fmt.alloc_print(
            b.al(),
            $": it may be null, say what to use then, '({written} ?? …)[…]', or write '{written}.![…]' (panics on null)"
        );
}

/// 切了单独的一个值（p[0..1]，p 是 *T；Zig 里这样写）：一个元素的切片怎么写。base：查过的 node，穿过指针的是 deref
pub fn one_as_slice(b: *Body, node: *const ast.Node, base: *const hir.Expr) []const u8 {
    const written = n_text(b, node.span);
    const text = if (node.data is .ident) written else fmt.alloc_print(b.al(), $"({written})");
    const p = if (base.data is .deref d) d.ty else base.ty;
    if (p.data is .pointer x) return fmt.alloc_print(
        b.al(),
        $"; a slice of just this one is '&.{{ {text}.* }}' (a copy), the one itself '({text} as [*]{if (x.is_const) "const " else ""}{tname(b, x.elem)})[0..1]'"
    );
    return fmt.alloc_print(b.al(), $"; a slice of just this one is '&.{{ {written} }}'");
}

// a[lo..hi] / a[lo..]：operator[..]，缺的上界是 a.len()
pub fn op_slice(b: *Body, t: *Type, base0: *hir.Expr, n: *ast.Node, se: ast.SliceExpr) *hir.Expr {
    var base = base0;
    const lenf = method_of(b.x.c.w, t, "len");
    if (se.hi == null and lenf == null) {
        rep(
            b, "S012", n.span,
            $"'{n_text(b, se.base.span)}[lo..]' needs '{t.named().!.display}.len()' for the upper bound{if (elements_field(t)) |in| fmt.alloc_print(b.al(), $": its elements are in '.{in}', write '{n_text(b, se.base.span)}.{in}[lo..]'") else ""}"
        );
        if (elements_field(t)) |in| { // args[1..]：切的是里面那段
            const at = b.at(.{ .begin = se.base.span.end, .end = se.base.span.end });
            b.x.c.fix(fmt.alloc_print(b.al(), $"write '.{in}'"), at, fmt.alloc_print(b.al(), $".{in}"));
        }
        return error_expr(b, n.span);
    }
    const pre = new_block(b, n.span);
    if (se.hi == null and base.data != .local and base.data != .global) {
        // a 要用两次（a.len() 和 operator[..]）：先存起来，位置存地址、值存值
        if (is_place(base)) {
            base = steady(b, base, pre, "__base");
        } else {
            const at = n_span(b, base);
            const l = hidden_local(b, "__base", base.ty, at);
            l.is_mut = true;
            pre.stmts.push(b.al(), var_stmt(b, at, l, base));
            base = local_ref(b, l, at);
        }
    }
    const lo = check(b, se.lo, null);
    var hi: *hir.Expr = undefined;
    if (se.hi) |h| {
        hi = check(b, h, null);
    } else { // 上界用 a.len()
        const lf = lenf.!;
        const sig = lf.ty ?? return error_expr(b, n.span);
        if (sig.data.function.params.len != 1) {
            rep(b, "S012", n.span, $"'{t.named().!.display}.len' should take only self");
            return error_expr(b, n.span);
        }
        const self = self_value(
            b, base, sig.data.function.params[0], t, se.base.span, "len"
        ) ?? return error_expr(b, n.span);
        const xs = mem.alloc(b.al(), *hir.Expr, 1);
        xs[0] = self;
        hi = mk(b, sig.data.function.ret, n.span, .{ .call = .{ .callee = lf, .args = xs } });
    }
    if (is_err(lo.ty) or is_err(hi.ty)) return error_expr(b, n.span);
    const f = pick_op(b, t, "operator[..]", &.{ base, lo, hi }, n.span);
    if (f == null) {
        if (t.named().!.ops.contains("operator[..]")) {
            rep(b, "S012", n.span, $"{t.named().!.display} has no 'operator[..]' taking these bounds");
        } else {
            const inside = elements_field(t); // xs[0..3]，xs 是 List：元素在 .items 里
            rep(
                b, "S002", n.span,
                $"can't slice {t.named().!.display}{if (inside) |x| fmt.alloc_print(b.al(), $": its elements are in '.{x}', a slice") else $" (only arrays, slices and types with 'operator[..]'){one_as_slice(b, se.base, base0)}"}"
            );
            if (inside) |x| {
                const end = se.base.span.end;
                b.x.c.fix(
                    fmt.alloc_print(b.al(), $"slice its '.{x}'"), b.at(.{ .begin = end, .end = end }),
                    fmt.alloc_print(b.al(), $".{x}")
                );
            }
        }
        return error_expr(b, n.span);
    }
    const r = call_op(b, f, &.{ base, lo, hi }, n.span);
    return if (is_err(r.ty)) r else with_pre(b, pre, r, n.span);
}

// a op= b：写了 operator+= 就用它（原地改）；没写就是 a = a + b，a 的位置只算一次
pub fn op_assign(b: *Body, n: *ast.Node, a: ast.Assign, lhs: *hir.Expr, t: *Type) ?*hir.Stmt {
    const tok = tok_text(a.op);
    const in_place = fmt.alloc_print(b.al(), $"operator{tok}");
    const bin_name = fmt.alloc_print(b.al(), $"operator{tok[0 .. ^1]}");
    if (t.named().!.ops.contains(in_place)) {
        const y = op_operand(b, a.rhs, t, in_place, 2, 1);
        if (is_err(y.ty)) return null;
        const f = pick_op(b, t, in_place, &.{ lhs, y }, n.span);
        if (f == null) {
            _ = no_op(b, t, in_place, n.span, y);
            return null;
        }
        return st(b, n.span, .{ .expr = call_op(b, f, &.{ lhs, y }, n.span) });
    }
    const blk = new_block(b, n.span);
    const place = once(b, lhs, blk);
    return store_back(b, n, blk, place, op_binary(b, bin_name, place, a.rhs, null, n.span, n.span));
}

/// 十进制、定点的 a += b：运算是函数调用或者带小数位的乘除，不是机器的一条指令，写成 a = a + b
pub fn number_assign(b: *Body, n: *ast.Node, a: ast.Assign, lhs: *hir.Expr, op: hir.BinOp) ?*hir.Stmt {
    const blk = new_block(b, n.span);
    const place = once(b, lhs, blk);
    const rhs = expr(b, a.rhs, lhs.ty);
    if (is_err(rhs.ty)) return null;
    const v = if (lhs.ty.is_decimal()) decimal_binary(b, op, place, rhs, n.span, n.span)
        else fixed_binary(b, op, place, rhs, n.span, n.span);
    return store_back(b, n, blk, place, v);
}

// 复合赋值的左边要读一次、写一次，里面的下标、调用只算一次：不是变量的先取地址存进 blk
fn once(b: *Body, lhs: *hir.Expr, blk: *hir.Block) *hir.Expr {
    if (lhs.data == .local or lhs.data == .global) return lhs;
    const at = n_span(b, lhs);
    const addr = addr_of(b, lhs, at);
    const l = hidden_local(b, "__lhs", addr.ty, at);
    blk.stmts.push(b.al(), var_stmt(b, at, l, addr));
    return mk_at(b, lhs.ty, lhs.span, .{ .deref = local_ref(b, l, at) });
}

fn store_back(b: *Body, n: *ast.Node, blk: *hir.Block, place: *hir.Expr, v: *hir.Expr) ?*hir.Stmt {
    if (is_err(v.ty)) return null;
    const s = st(b, n.span, .{ .assign = .{ .lhs = place, .rhs = coerce(b, v, place.ty) } });
    if (blk.stmts.items.len == 0) return s;
    blk.stmts.push(b.al(), s);
    return st(b, n.span, .{ .block = blk });
}

// n 个一样的值 item 的数组 [n]T 写成什么：0 是 #zero([n]T)，别的是 #splat([n]T, x)
pub fn all_same(b: *Body, array: []const u8, item: []const u8) []const u8 {
    const zero = item in .{ "0", "0.0", "false" } or (item.starts_with("#zero(") and item.ends_with(")"));
    return if (zero) fmt.alloc_print(b.al(), $"#zero({array})")
        else fmt.alloc_print(b.al(), $"#splat({array}, {item})");
}

// [_]T{x} ** n（Zig 的一串一样的值）该写成什么；里面不止一个值的、又套着一层重复的、不是数组字面量的是 null
pub fn no_repeat(b: *Body, x: *const hir.Expr, count: *const ast.Node, span: ast.Span, op_span: ast.Span) bool {
    const w = repeated(b, x, count) ?? return false;
    rep(b, "S012", op_span, $"nothing repeats an array here: the same value everywhere is '{w}'");
    b.x.c.fix(fmt.alloc_print(b.al(), $"write '{w}'"), b.at(span), w);
    return true;
}

fn repeated(b: *Body, x: *const hir.Expr, count: *const ast.Node) ?[]const u8 {
    if (x.ty.data != .array or x.ty.data.array.len != 1) return null;
    const c = b.x.c;
    const rest = c.span_text(x.span).strip_prefix("[_]") ?? return null;
    const brace = rest.index_of("{") ?? return null;
    if (!rest.ends_with("}")) return null;
    const array = fmt.alloc_print(b.al(), $"[{c.span_text(b.at(count.span))}]{rest[0..brace].trim()}");
    const item = rest[brace + 1 .. rest.len - 1].trim();
    return if (item.contains("**")) null else all_same(b, array, item); // 套着的：里面的先改好
}

// ---------------------------------------------------------------- 结构比较（@derive(.eq) / .order 和元组的 ==、< 也用）

// 元组、编译器造的结构体的 ==、<（和 !=、<=、>、>=）：逐个元素比，规则同 @derive(.eq)、@derive(.order)——先比前面的，
// 可空的没有值在前（先后是 2027-01-01 自己定的，同 Rust、Python：挑最合适的一个时按几样依次比）。右边按左边的类型查
pub fn struct_compare(b: *Body, k: Tok, x0: *hir.Expr, y0: *hir.Expr, span: ast.Span, op_span: ast.Span) *hir.Expr {
    const t = x0.ty;
    if (is_err(y0.ty)) return error_expr(b, span);
    const pre = new_block(b, span);
    const x = hoist(b, watched(b, span, x0, "left"), pre, "__eq");
    const y = hoist(b, watched(b, span, y0, "right"), pre, "__eq");
    const si = t.data.struct_;
    var bad: ?usize = null;
    const order = k != .eq_eq and k != .bang_eq;
    const swap = k == .gt or k == .lt_eq; // 都从 < 来：a > b 是 b < a，a <= b 是 !(b < a)
    const found_r = if (order) fields_lt(b, t, if (swap) y else x, if (swap) x else y, span, &bad)
        else fields_eq(b, t, x, y, span, &bad);
    if (found_r == null) {
        const i = bad.!;
        const which = if (si.shape == .tuple) fmt.alloc_print(b.al(), $"element {i}")
            else fmt.alloc_print(b.al(), $"field '{si.fields.items[i].name}'");
        rep(b, "S002", op_span, $"{which} ({tname(b, si.fields.items[i].ty)}) has no {if (order) "<" else "=="}");
        return error_expr(b, span);
    }
    var r = found_r;
    if (k in .{ .bang_eq, .lt_eq, .gt_eq }) r = mk(b, b.tt().bool_t, span, .{ .unary = .{ .op = .not, .operand = r } });
    return with_pre(b, pre, r, span);
}

// 一对值的 ==：数、bool、枚举、指针、错误照 C，字符串比内容，元组逐个元素，结构体 / 联合用它的 operator==；不支持给 null
pub fn value_eq(b: *Body, x: *hir.Expr, y: *hir.Expr, span: ast.Span) ?*hir.Expr {
    const tt = b.tt();
    const t = x.ty;
    if (is_err(t)) return error_expr(b, span); // 不能当 false：and 后面取的名字就不登记了
    const own_eq = t.named() != null and t.named().!.ops.contains("operator==");
    if (t.is_numeric()
            or t.data == .bool_
            or (t.data == .enum_ and !own_eq)
            or t.data == .pointer
            or t.data == .error_set
            or types.is_string(t)) {
        return number_compare(b, .eq, x, y, span);
    }
    if (packed_struct(t)) { // 自己没写 '==' 的：整个整数比（同直接写 a == b），可空的、数组里的、@derive(.eq) 的字段都认
        named_ready(b.x.c.w, t);
        if (!t.named().!.ops.contains("operator==")) {
            const w = bits_type(b, t);
            return number_compare(b, .eq, to_bits(b, x, w), to_bits(b, y, w), span);
        }
    }
    if (t.data == .struct_ and t.data.struct_.structural()) {
        var bad: ?usize = null;
        return fields_eq(b, t, x, y, span, &bad);
    }
    if (t.data == .union_ and t.data.union_.choice) { // u64 | []const u8：没有名字、没处写 @derive，几种都比得了就能比（同元组）
        var bad: ?usize = null;
        return variants_eq(b, t, x, y, span, &bad);
    }
    if (t.data == .array and t.data.array.len > 16)
        return value_eq(b, array_slice(b, x, span), array_slice(b, y, span), span); // 大的当切片比：一个循环
    if (t.data == .array) { // 小的逐个元素展开
        var all: ?*hir.Expr = null;
        for i in [0..t.data.array.len) {
            const idx = mk(b, tt.usize_t(), span, .{ .int = i as i512 });
            const ex = mk(b, t.data.array.elem, span, .{ .index = .{ .base = x, .index = idx, .checked = false } });
            const ey = mk(b, t.data.array.elem, span, .{ .index = .{ .base = y, .index = idx, .checked = false } });
            const e = value_eq(b, ex, ey, span) ?? return null;
            all = if (all) |prev| mk(b, tt.bool_t, span, .{ .logical = .{ .is_and = true, .lhs = prev, .rhs = e } })
                else e;
        }
        return all ?? mk(b, tt.bool_t, span, .{ .bool_ = true });
    }
    if (t.data == .vector) { // 每个分量都一样（矩阵当一串数比）
        const v = t.data.vector;
        if (!v.elem.is_numeric() and v.elem.data != .bool_) return null;
        const flat = tt.vector(v.elem, v.len, 0);
        const px = if (v.rows > 0) mk(b, flat, span, .{ .cast = .{ .kind = .reinterpret, .value = x } }) else x;
        const py = if (v.rows > 0) mk(b, flat, span, .{ .cast = .{ .kind = .reinterpret, .value = y } }) else y;
        const lanes = mk(b, tt.vector(tt.bool_t, v.len, 0), span, .{ .compare = .{ .op = .eq, .lhs = px, .rhs = py } });
        return intrinsic(b, tt.bool_t, span, .reduce_and, &.{lanes});
    }
    if (t.data == .slice) { // 一样长、逐个元素一样（字符串在上面）：元素比得了才行
        const probe = mk(b, t.data.slice.elem, span, .undef);
        if (value_eq(b, probe, probe, span) == null) return null;
        return slice_helper(b, "eql", &.{ x, y }, span);
    }
    if (t.data == .optional and !t.is_optional_pointer()) { // 两边都没有值，或者都有而且一样
        const vx = mk(b, t.data.optional, span, .{ .opt_value = .{ .opt = x, .checked = false } });
        const vy = mk(b, t.data.optional, span, .{ .opt_value = .{ .opt = y, .checked = false } });
        const same = value_eq(b, vx, vy, span) ?? return null;
        const hx = mk(b, tt.bool_t, span, .{ .opt_has = x });
        const hy = mk(b, tt.bool_t, span, .{ .opt_has = y });
        const no = mk(b, tt.bool_t, span, .{ .bool_ = false });
        const none = mk(b, tt.bool_t, span, .{ .compare = .{ .op = .eq, .lhs = hx, .rhs = no } });
        const value = mk(b, tt.bool_t, span, .{ .logical = .{ .is_and = false, .lhs = none, .rhs = same } });
        const both = mk(b, tt.bool_t, span, .{ .compare = .{ .op = .eq, .lhs = hx, .rhs = hy } });
        return mk(b, tt.bool_t, span, .{ .logical = .{ .is_and = true, .lhs = both, .rhs = value } });
    }
    if (t.named() != null) {
        named_ready(b.x.c.w, t); // 它的 @derive 先生成
        if (pick_op(b, t, "operator==", &.{ x, y }, span)) |f| {
            if (f.ty.!.data.function.ret.data == .bool_) return call_op(b, f, &.{ x, y }, span);
        }
    }
    return null;
}

// 数组的 == / !=（自己定的，2026-12-26：和元组、字符串一样按内容比；右边已经转成一样的类型了）
pub fn array_eq(b: *Body, k: Tok, x0: *hir.Expr, y0: *hir.Expr, span: ast.Span, op_span: ast.Span) *hir.Expr {
    const pre = new_block(b, span);
    const x = steady(b, watched(b, span, x0, "left"), pre, "__eq");
    const y = steady(b, watched(b, span, y0, "right"), pre, "__eq");
    var r = value_eq(b, x, y, span) ?? {
        rep(
            b, "S002", op_span,
            if (x0.ty.data == .array) $"can't compare {tname(b, x0.ty)}: its elements ({tname(b, x0.ty.data.array.elem)}) have no =="
            else $"can't compare {tname(b, x0.ty)}: one of its alternatives has no =="
        );
        return error_expr(b, span);
    };
    if (k == .bang_eq) r = mk(b, b.tt().bool_t, span, .{ .unary = .{ .op = .not, .operand = r } });
    return with_pre(b, pre, r, span);
}

/// 要用好几次的一个位置、值：只算一次。变量、它的字段这样怎么算都是同一处的原样给回去；别的有地址的（f().*、xs[next()]）
/// 记住地址，不拷贝；没有地址的放进临时变量。一个 hir.Expr 摆进两处就是算两遍，摆以前经它
pub fn steady(b: *Body, e: *hir.Expr, pre: *hir.Block, name: []const u8) *hir.Expr {
    if (stays(e)) return e;
    if (!is_place(e)) return hoist(b, e, pre, name);
    const at = n_span(b, e);
    const addr = addr_of(b, e, at);
    const l = hidden_local(b, name, addr.ty, at);
    pre.stmts.push(b.al(), var_stmt(b, at, l, addr));
    return mk_at(b, e.ty, e.span, .{ .deref = local_ref(b, l, at) });
}

// 再算一次还是这一处：没有调函数，经过的指针、下标都是不会变的
fn stays(e: *hir.Expr) bool {
    return switch (e.data) {
        .local, .global => true,
        .field => |f| if (f.base.ty.data == .pointer) unchanging(f.base) else stays(f.base),
        .deref => |p| unchanging(p),
        .payload => |p| !p.checked and stays(p.base),
        .opt_value => |o| !o.checked and stays(o.opt),
        .err_value => |eu| stays(eu),
        else => false,
    };
}

fn unchanging(p: *hir.Expr) bool {
    return p.data == .local and !p.data.local.is_mut;
}

// 两个数组 a < b（和 <=、>、>=）：字典序，同元组、切片（2027-01-01 自己定的，同 Rust；“类型 × 操作”的表扫出来的）；元素比不了先后是 null
pub fn array_order(b: *Body, k: Tok, x0: *hir.Expr, y0: *hir.Expr, span: ast.Span) ?*hir.Expr {
    const pre = new_block(b, span);
    const x = hoist(b, x0, pre, "__lt");
    const y = hoist(b, y0, pre, "__lt");
    const swap = k == .gt or k == .lt_eq;
    const r = value_lt(b, if (swap) y else x, if (swap) x else y, span) ?? return null;
    const negate = k == .lt_eq or k == .gt_eq;
    return with_pre(
        b, pre, if (negate) mk(b, b.tt().bool_t, span, .{ .unary = .{ .op = .not, .operand = r } }) else r, span
    );
}

/// 数组的位置当只读的切片用
pub fn array_slice(b: *Body, x: *hir.Expr, span: ast.Span) *hir.Expr {
    return coerce(b, addr_of(b, x, span), b.tt().slice(x.ty.data.array.elem, true));
}

// 逐个字段比 ==：x、y 是 pure 的；字段不支持时 bad 记第几个、给 null
pub fn fields_eq(b: *Body, t: *Type, x: *hir.Expr, y: *hir.Expr, span: ast.Span, bad: *?usize) ?*hir.Expr {
    const tt = b.tt();
    var all: ?*hir.Expr = null;
    for f, i in t.data.struct_.fields.items, [0..) {
        const fx = mk(b, f.ty, span, .{ .field = .{ .base = x, .index = i as u32 } });
        const fy = mk(b, f.ty, span, .{ .field = .{ .base = y, .index = i as u32 } });
        const e = value_eq(b, fx, fy, span);
        if (e == null) {
            if (bad.* == null) bad.* = i;
            continue;
        }
        all = if (all) |prev| mk(b, tt.bool_t, span, .{ .logical = .{ .is_and = true, .lhs = prev, .rhs = e } }) else e;
    }
    if (bad.* != null) return null;
    return all ?? mk(b, tt.bool_t, span, .{ .bool_ = true });
}

// 一对值的 <（@derive(.order) 的字段）：数、bool、枚举按整数；结构体用它的 operator<，没名字的逐个字段比；没有值的在前；
// 文字、切片按字典序；不支持给 null
pub fn value_lt(b: *Body, x: *hir.Expr, y: *hir.Expr, span: ast.Span) ?*hir.Expr {
    const t = x.ty;
    const own_lt = t.named() != null and t.named().!.ops.contains("operator<");
    if (t.is_numeric() or t.data == .bool_ or (t.data == .enum_ and !own_lt))
        return number_compare(b, .lt, x, y, span);
    const tt = b.tt();
    if (t.data == .struct_ and t.data.struct_.structural()) {
        var bad: ?usize = null;
        return fields_lt(b, t, x, y, span, &bad);
    }
    if (t.data == .array) return value_lt(b, array_slice(b, x, span), array_slice(b, y, span), span); // 字典序，同切片
    if (t.data == .slice) { // 元素比得了先后才行
        const probe = mk(b, t.data.slice.elem, span, .undef);
        if (value_lt(b, probe, probe, span) == null) return null;
        return slice_helper(b, "precedes", &.{ x, y }, span);
    }
    if (t.data == .optional and !t.is_optional_pointer()) { // y 有值，而且 x 没有、或者里面的小
        const vx = mk(b, t.data.optional, span, .{ .opt_value = .{ .opt = x, .checked = false } });
        const vy = mk(b, t.data.optional, span, .{ .opt_value = .{ .opt = y, .checked = false } });
        const inside = value_lt(b, vx, vy, span) ?? return null;
        const hx = mk(b, tt.bool_t, span, .{ .opt_has = x });
        const hy = mk(b, tt.bool_t, span, .{ .opt_has = y });
        const yes = mk(b, tt.bool_t, span, .{ .bool_ = true });
        const r = mk(b, tt.bool_t, span, .{ .if_expr = .{ .cond = hx, .then = inside, .otherwise = yes } });
        return mk(b, tt.bool_t, span, .{ .logical = .{ .is_and = true, .lhs = hy, .rhs = r } });
    }
    if (t.named() != null) {
        named_ready(b.x.c.w, t);
        if (pick_op(b, t, "operator<", &.{ x, y }, span)) |f| {
            if (f.ty.!.data.function.ret.data == .bool_) return call_op(b, f, &.{ x, y }, span);
        }
    }
    return null;
}

// @derive(.order)：按字段的先后，a.f < b.f 就是 true、b.f < a.f 就是 false、一样就看下一个（只用字段的 <）
pub fn fields_lt(b: *Body, t: *Type, x: *hir.Expr, y: *hir.Expr, span: ast.Span, bad: *?usize) ?*hir.Expr {
    const tt = b.tt();
    var r = mk(b, tt.bool_t, span, .{ .bool_ = false });
    const fields = t.data.struct_.fields.items;
    var i = fields.len;
    while (i > 0) {
        i -= 1;
        const ft = fields[i].ty;
        const fx = mk(b, ft, span, .{ .field = .{ .base = x, .index = i as u32 } });
        const fy = mk(b, ft, span, .{ .field = .{ .base = y, .index = i as u32 } });
        const lt = value_lt(b, fx, fy, span);
        const gt = if (lt != null) value_lt(b, fy, fx, span) else null;
        if (lt == null or gt == null) {
            if (bad.* == null) bad.* = i;
            continue;
        }
        const yes = mk(b, tt.bool_t, span, .{ .bool_ = true });
        const no = mk(b, tt.bool_t, span, .{ .bool_ = false });
        const inner = mk(b, tt.bool_t, span, .{ .if_expr = .{ .cond = gt, .then = no, .otherwise = r } });
        r = mk(b, tt.bool_t, span, .{ .if_expr = .{ .cond = lt, .then = yes, .otherwise = inner } });
    }
    return if (bad.* == null) r else null;
}

// x in lo..hi → lo <= x and x < hi（x 只算一次）；x in xs → xs.contains(x)
pub fn in_expr(b: *Body, n: *ast.Node, ie: ast.InExpr) *hir.Expr {
    return membership_result(b, membership(b, n, ie), ie.negated, n.span);
}

fn membership_result(b: *Body, value: *hir.Expr, negated: bool, span: ast.Span) *hir.Expr {
    if (!negated or is_err(value.ty)) return value;
    const ty = b.tt().bool_t;
    return mk(b, ty, span, .{ .unary = .{ .op = .not, .operand = coerce(b, value, ty) } });
}

fn membership(b: *Body, n: *ast.Node, ie: ast.InExpr) *hir.Expr {
    const tt = b.tt();
    if (ie.set.data is .range r) {
        var x = check(b, ie.value, null);
        const want: ?*Type = if (x.ty.is_untyped()) null else x.ty;
        var lo = if (r.lo) |bound| check(b, bound, want) else x;
        var hi = if (r.hi) |bound| check(b, bound, want) else x;
        if (is_err(x.ty) or is_err(lo.ty) or is_err(hi.ty)) return error_expr(b, n.span);
        // 三个落到同一个类型上（x 可能在第二次才落地，所以 lo 再跟一次）
        if (!unify(b, &x, &lo, ie.op_span) or !unify(b, &x, &hi, ie.op_span) or !unify(b, &x, &lo, ie.op_span))
            return error_expr(b, n.span);
        if (!x.ty.is_numeric()) {
            rep(b, "S002", ie.op_span, $"'in' with a range needs numbers, found {tname(b, x.ty)}");
            return error_expr(b, n.span);
        }
        if (x.ty.is_untyped()) { // 都是字面量：落到最宽的类型上
            const to = if (x.ty.data == .untyped_int) tt.int_t(64, true, false) else tt.f64_t();
            x = coerce(b, x, to);
            lo = coerce(b, lo, to);
            hi = coerce(b, hi, to);
        }
        const pre = new_block(b, n.span);
        x = membership_value(b, pre, x, ie.value.span);
        const ge = number_compare(b, if (r.open_left) .lt else .le, lo, x, n.span);
        const lt = number_compare(b, if (r.inclusive) .le else .lt, x, hi, n.span);
        const both = if (r.lo == null) lt
            else if (r.hi == null) ge
            else mk(b, tt.bool_t, n.span, .{ .logical = .{ .is_and = true, .lhs = ge, .rhs = lt } });
        return if (pre.stmts.items.len == 0) both else stmt_expr(b, tt.bool_t, n.span, pre, both);
    }
    if (ie.set.data is .anon_init items) return listed(b, n, ie, items);
    const set = check(b, ie.set, null);
    if (is_err(set.ty)) return error_expr(b, n.span);
    if (set.ty.data is .struct_ t) if (t.shape == .tuple) return in_tuple(b, n, ie, set, t);
    const args = mem.alloc(b.al(), *ast.Node, 1);
    args[0] = ie.value;
    const c = ast.Call{ .callee = ie.set, .args };
    const result = one_byte(b, n, ie, set) ?? contains_call(b, n, ie, set, c);
    if (result.data != .call or result.data.call.args.len != 2 or is_err(result.ty)) return result;
    // 普通调用先读接收者。这里按源码顺序先读 x，再算容器，即使后者会改写 x 也一样。
    const pre = new_block(b, n.span);
    result.data.call.args[1] = membership_value(b, pre, result.data.call.args[1], ie.value.span);
    return if (pre.stmts.items.len == 0) result else stmt_expr(b, result.ty, n.span, pre, result);
}

// 列出的一项是区间：x 已经算好了，两头照它的类型查。报过错的是 null
fn within(b: *Body, x: *hir.Expr, r: ast.Range, at: ast.Span) ?*hir.Expr {
    if (!x.ty.is_numeric()) {
        rep(b, "S002", at, $"'in' with a range needs numbers, found {tname(b, x.ty)}");
        return null;
    }
    const lo = if (r.lo) |bound| coerce(b, check(b, bound, x.ty), x.ty) else null;
    const hi = if (r.hi) |bound| coerce(b, check(b, bound, x.ty), x.ty) else null;
    if (lo) |e| if (is_err(e.ty)) return null;
    if (hi) |e| if (is_err(e.ty)) return null;
    const ge = if (lo) |e| number_compare(b, if (r.open_left) .lt else .le, e, x, at) else null;
    const lt = if (hi) |e| number_compare(b, if (r.inclusive) .le else .lt, x, e, at) else null;
    const above = ge ?? return lt;
    const below = lt ?? return above;
    return mk(b, b.tt().bool_t, at, .{ .logical = .{ .is_and = true, .lhs = above, .rhs = below } });
}

// x in .{ a, b, c }：x == a or x == b or x == c（x 只算一次）；列出的按 x 的类型查（.名字 是它的成员），x 是联合时比的是标签
fn listed(b: *Body, n: *ast.Node, ie: ast.InExpr, items: []ast.InitItem) *hir.Expr {
    const tt = b.tt();
    var x = check(b, ie.value, null);
    if (is_err(x.ty)) return error_expr(b, n.span);
    if (x.ty.is_untyped()) x = coerce(b, x, if (x.ty.data == .untyped_int) tt.int_t(64, true, false) else tt.f64_t());
    if (x.ty.data == .union_ and !x.ty.named().!.ops.contains("operator==")) {
        if (x.ty.data.union_.tag) |tag| x = mk_at(b, tag, x.span, .{ .tag_of = x });
    }
    // name.to_lower_ascii(a) in .{ ".png", ".jpg" }：[]u8 只是拿来比，列出的是只读的字面量
    if (x.ty.data is .slice s) if (!s.is_const) { x = coerce(b, x, tt.slice(s.elem, true)); };
    const pre = new_block(b, n.span);
    x = membership_value(b, pre, x, ie.value.span);
    var any: ?*hir.Expr = null;
    for it in items {
        if (it.name.len != 0 or it.spread) {
            rep(b, "S002", it.value.span, $"'in .{{ … }}' takes a list of values");
            return error_expr(b, n.span);
        }
        if (it.value.data is .switch_range r) { // x in .{ 1, in [5..9] }
            const inside = within(b, x, r, it.value.span) ?? return error_expr(b, n.span);
            if (any == null) b.runtime_depth += 1;
            any = if (any) |prev| mk(b, tt.bool_t, n.span, .{
                .logical = .{ .is_and = false, .lhs = prev, .rhs = inside }
            }) else inside;
            continue;
        }
        const y = expr(b, it.value, x.ty);
        if (is_err(y.ty)) return error_expr(b, n.span);
        const same: ?*hir.Expr = if (x.data == .type_value and y.data == .type_value) // T in .{ u8, u16 }：编译期就知道
            mk(b, tt.bool_t, it.value.span, .{ .bool_ = x.data.type_value == y.data.type_value })
            else value_eq(b, x, y, it.value.span);
        if (same == null) {
            rep(b, "S002", ie.op_span, $"can't compare {tname(b, x.ty)} with '=='");
            return error_expr(b, n.span);
        }
        if (any == null) b.runtime_depth += 1; // 第二个起不一定算
        any = if (any) |prev| mk(b, tt.bool_t, n.span, .{ .logical = .{ .is_and = false, .lhs = prev, .rhs = same } })
            else same;
    }
    if (any != null) b.runtime_depth -= 1;
    const r = any ?? mk(b, tt.bool_t, n.span, .{ .bool_ = false });
    return if (pre.stmts.items.len == 0) r else stmt_expr(b, tt.bool_t, n.span, pre, r);
}

// const pictures = .{ ".png", ".jpg" }; ext in pictures：同写在 in 后面的 .{ … }，逐个比
fn in_tuple(b: *Body, n: *ast.Node, ie: ast.InExpr, set: *hir.Expr, t: *types.StructInfo) *hir.Expr {
    var x = check(b, ie.value, null);
    if (is_err(x.ty)) return error_expr(b, n.span);
    if (x.ty.data is .slice s) if (!s.is_const) { x = coerce(b, x, b.tt().slice(s.elem, true)); };
    const pre = new_block(b, n.span);
    x = membership_value(b, pre, x, ie.value.span);
    const all = membership_value(b, pre, set, ie.set.span);
    var any: ?*hir.Expr = null;
    for f, i in t.fields.items, [0..) {
        const y = coerce(b, mk(b, f.ty, ie.set.span, .{ .field = .{ .base = all, .index = i as u32 } }), x.ty);
        if (is_err(y.ty)) return error_expr(b, n.span);
        const same = value_eq(b, x, y, n.span) ?? {
            rep(b, "S002", ie.op_span, $"can't compare {tname(b, x.ty)} with '=='");
            return error_expr(b, n.span);
        };
        any = if (any) |prev| mk(b, b.tt().bool_t, n.span, .{ .logical = .{
            .is_and = false,
            .lhs = prev,
            .rhs = same
        } })
            else same;
    }
    const r = any ?? mk(b, b.tt().bool_t, n.span, .{ .bool_ = false });
    return with_pre(b, pre, r, n.span);
}

fn membership_value(b: *Body, pre: *hir.Block, x: *hir.Expr, span: ast.Span) *hir.Expr {
    if (is_constant(x) or is_err(x.ty)) return x;
    const saved = hidden_local(b, "__in", x.ty, span);
    pre.stmts.push(b.al(), var_stmt(b, span, saved, x));
    return local_ref(b, saved, span);
}

// c in "abc"，c 是一个 u8：在字节里找这一个（字节切片的 contains 收的是一段，不用它）；不是这样写的是 null
fn one_byte(b: *Body, n: *ast.Node, ie: ast.InExpr, set: *hir.Expr) ?*hir.Expr {
    const recv = builtin_receiver(b, set, ie.set.span) ?? return null;
    if (recv.ty.data != .slice or !is_byte(recv.ty.data.slice.elem)) return null;
    const w = b.x.c.w;
    const mark = w.mark();
    const x = check(b, ie.value, null);
    if (!is_byte(x.ty)) { // 是一段：照普通的 contains 再查，这一遍报的不要
        w.rewind(mark);
        return null;
    }
    return slice_helper(b, "contains", &.{ recv, x }, n.span);
}

fn is_byte(t: *const Type) bool {
    return t.data == .int and t.data.int.bits == 8 and !t.data.int.is_signed;
}

fn contains_call(b: *Body, n: *ast.Node, ie: ast.InExpr, set: *hir.Expr, c: ast.Call) *hir.Expr {
    if (call_builtin_method(b, n, c, set, ie.set.span, "contains")) |result| return result;
    const func = contains_method(b, set, ie.op_span) ?? return error_expr(b, n.span);
    const self = self_value(
        b, set, func.ty.!.data.function.params[0], func.owner.!, ie.set.span, func.display
    ) ?? return error_expr(b, n.span);
    return call_direct(b, n, func, self, c);
}

fn contains_method(b: *Body, set: *hir.Expr, op_span: ast.Span) ?*hir.Function {
    var st_t = set.ty;
    if (st_t.data == .pointer and !st_t.data.pointer.many) st_t = st_t.data.pointer.elem;
    const func = (if (st_t.named() != null) method_of(b.x.c.w, st_t, "contains") else null);
    if (func == null) {
        if (items_field(st_t)) { // x in xs（List）：元素在 .items 里
            rep(
                b, "S012", op_span,
                $"'in' looks through a slice, and {tname(b, set.ty)} keeps its elements in '.items': write 'x in xs.items'"
            );
            const whole = b.x.c.span_text(set.span);
            b.x.c.fix("write '.items'", set.span, fmt.alloc_print(b.al(), $"{whole}.items"));
            return null;
        }
        rep(b, "S012", op_span, $"'in' calls 'contains', and {tname(b, set.ty)} has no method 'contains'");
        return null;
    }
    const sig = func.ty ?? return null;
    if (sig.data.function.params.len != 2) {
        rep(b, "S012", op_span, $"'{func.display}' should take self and the value for 'in'");
        return null;
    }
    if (func.unit != b.x.c.unit and !func.decl.is_pub) {
        rep(b, "S017", op_span, $"'{func.display}' is not pub");
        return null;
    }
    return func;
}

// 数学符号的实参已经为重载检查过，不能再查一遍。没有单独定义 ∉ 时优先复用 ∈。
fn symbol_membership(
    b: *Body, x: *hir.Expr, set: *hir.Expr, negated: bool, span: ast.Span, op_span: ast.Span
) *hir.Expr {
    if (negated) {
        if (overloaded_binary(b, "operator∈", x, set, span, op_span)) |v| return membership_result(b, v, true, span);
    }
    const pre = new_block(b, span);
    const at = n_span(b, set);
    var result: *hir.Expr = undefined;
    if (builtin_receiver(b, set, at)) |recv| {
        const sym = builtin_method(b, recv.ty, "contains");
        if (sym == null) {
            rep(b, "S012", op_span, $"{tname(b, set.ty)} has no method 'contains'");
            return error_expr(b, span);
        }
        const f = (if (sym.generic) instantiate(b, sym, &.{ recv, x }, op_span)
            else sym.func) ?? return error_expr(b, span);
        result = call_op(b, f, &.{ recv, x }, span);
    } else {
        const f = contains_method(b, set, op_span) ?? return error_expr(b, span);
        result = call_op(b, f, &.{ set, x }, span);
    }
    if (result.data != .call) return result;
    result.data.call.args[1] = membership_value(b, pre, result.data.call.args[1], n_span(b, x));
    return with_pre(b, pre, membership_result(b, result, negated, span), span);
}
