//*
用到的函数：根包的函数照旧都查，依赖包（std 和别的包）里声明的只定签名、体等用到了才查
（hir.Function.body_pending）。每查完一个体，走一遍它的 HIR：调的、取地址 / 当 Fn 的、接口的函数表用到的函数，
还没查体的排进它模块的队列（check_world 反复跑到没有新的）；读到的全局变量走它的初值。
同一个走法也用来算运行时走得到的函数：局部的地址交出函数（S031，safety.md 第 2 节：只认明显的）只报这些里的。
*//

import std.core.fmt;
import std.core.collections.{List, Set};
import basalt.front.load.{no_unit};
import basalt.syntax.ast;
import .lent;
import .hir;
import .types;
import .types.{Type};

// 走 HIR 时碰到一个用到的函数怎么办（按需查体、或者记成走得到）；globals 时也走读到的全局变量的初值（记在 World 里，只走一次）
const Walk = struct {
    w: *World,
    visit: Fn(*hir.Function) void,
    globals: bool = false,
    from: ?u32 = null, // 正在走的代码在哪个模块：用到别的模块的函数、全局变量时记 used_outside（生成时外部链接）
    owner: ?*hir.Function = null, // 正在走谁的体
    edges: bool = false, // 用到的函数记进 owner.uses
};

// 体里有别的文件里写的代码（贴进来的函数、插值字符串、默认参数）：那个文件改了，这个函数的位置也跟着变（update.bsl）
fn note_foreign(k: *const Walk, s: Span) void {
    const f = k.owner ?? return;
    if (s.unit == f.unit or s.end == 0 or !k.w.prog.editable) return;
    const list = k.w.foreign.get_or_put(k.w.a, s.unit, .{});
    if (list.items.len == 0 or list.items[^1] != f) list.push(k.w.a, f);
}

fn use_fn(k: *const Walk, f: *hir.Function) void {
    f.used = true;
    if (k.from) |u| {
        if (hir.emit_unit(f) != u) f.used_outside = true;
    }
    if (k.edges) {
        if (k.owner) |o| {
            if (o.uses.items.len == 0 or o.uses.items[^1] != f) o.uses.push(k.w.a, f); // 连着调同一个的只记一次
        }
    }
    k.visit(f);
}

// 依赖包里的函数要用到了：体还没查的排进它模块的队列（查完以后 check_bodies 会走它）
pub fn want(w: *World, g: *hir.Function) void {
    if (!g.body_pending) return;
    g.body_pending = false;
    w.mods[g.unit].bodies.push(w.a, g);
    wake(w, g.unit);
}

// 只是顺带读进来的模块（同文件夹的兄弟）里有函数用到了：它 import 的模块从现在起有人要
fn wake(w: *World, unit: u32) void {
    const u = &w.prog.units.items[unit];
    if (u.requested or u.awake) return;
    u.awake = true;
    for x in u.imports.items { ask(w, x.target.unit); }
}

// 用到了一个 extern fn：读进来的、还没人要的模块里有同名的 export fn，就要它（同链接器从静态库里取成员；std.core.testing 用
// std.diag.runtime.test_alloc 的分配器靠它）。只给编完整的程序补：编成库的、JIT 里跑的由最终的程序、宿主进程给
fn supply(w: *World, g: *const hir.Function) void {
    if (!g.is_extern or !w.prog.whole or w.prog.object_library) return;
    if (w.exports.get(g.symbol)) |f| want(w, f);
}

// 有人要这个模块了：里面的 export fn 当根，它 import 的接着要
fn ask(w: *World, unit: u32) void {
    if (unit == no_unit or w.prog.units.items[unit].requested) return;
    w.prog.units.items[unit].requested = true;
    for f in w.mods[unit].held.items { want(w, f); }
    for x in w.prog.units.items[unit].imports.items { ask(w, x.target.unit); }
}

// 查完的函数体（和它用到的、已经查过的）：用到的依赖包的函数排进各自的队列
pub fn reach(w: *World, f: *hir.Function) void {
    var work = List(*hir.Function).init(w.a);
    defer work.deinit();
    var walk = Walk{ .w, .visit = |g| => {
        if (g.body_pending) {
            want(w, g);
        } else if (g.body == null) {
            supply(w, g);
        } else if (!w.reached.contains(g)) {
            w.reached.put(w.a, g);
            work.push(g);
        }
    }, .globals = true, .edges = true };
    if (f.body == null) return supply(w, f);
    if (w.reached.contains(f)) return;
    w.reached.put(w.a, f);
    work.push(f);
    while (work.pop()) |g| {
        walk.from = hir.emit_unit(g);
        walk.owner = g;
        g.uses.clear(); // 改过重查的体：重新记
        walk_block(&walk, g.body.!);
    }
}

// 所有全局变量的初值（生成时都写出来，初值里可能放着函数的地址）
pub fn reach_globals(w: *World) void {
    var i: usize = 0;
    while (i < w.globals.items.len) : (i += 1) { // 走的时候可能造出新的：按下标
        const g = w.globals.items[i];
        if (w.reached_globals.contains(g)) continue;
        w.reached_globals.put(w.a, g);
        if (g.init) |e| {
            const walk = Walk{
                .w,
                .visit = |f| => if (f.body_pending) want(w, f) else reach(w, f),
                .globals = true,
                .from = g.unit
            }; // 初值里放着别的包的函数（体还没查）：排进它那个包的队列
            walk_expr(&walk, e);
        }
    }
}

// 要重查的那些函数里的 lambda：重查时各造新的，这一版的从要生成的函数里拿掉（不然每改一次多出一套，上一版有错的那套
// 生成出来是坏的），给出拿掉了哪些。别的函数还指着的留着：编译期拿它当参数造出来的实例（全局变量的初值指不到它：
// 编译期跑过的函数变了是整个重查，touched）
pub fn old_lambdas(w: *World, funcs: []const *hir.Function) Set(*hir.Function) {
    var gone: Set(*hir.Function) = .{};
    for f in w.functions.items {
        var up = f.lambda_of;
        while (up) |x| : (up = x.lambda_of) { if (funcs.contains(x)) { gone.put(w.a, f); break; } }
    }
    if (gone.len() == 0) return gone;
    var more = true;
    while (more) { // 留下来的又用着别的
        more = false;
        for f in w.functions.items {
            if (gone.contains(f) or funcs.contains(f)) continue;
            for u in f.uses.items { more = gone.remove(u) or more; }
        }
    }
    var kept: usize = 0;
    for f in w.functions.items {
        if (gone.contains(f)) { _ = w.reached.remove(f); continue; }
        w.functions.items[kept] = f;
        kept += 1;
    }
    w.functions.items = w.functions.items[0..kept];
    return gone;
}

fn walk_block(k: *const Walk, b: *hir.Block) void {
    for s in b.stmts.items { walk_stmt(k, s); }
}

fn walk_stmt(k: *const Walk, s: *hir.Stmt) void {
    note_foreign(k, s.span);
    switch (s.data) {
        .compound_assign => |a| wide_binary(k.w, a.op, a.lhs.ty, a.rhs.ty),
        else => {},
    }
    hir.each_part(s, |e| => walk_expr(k, e), |x| => walk_stmt(k, x));
}

// 看操作数的实际类型，涵盖别名、#Int、向量和泛型。移位量在非二次幂位宽上可能先取模。
// LLVM 的宽除法（__udivti3 这些，wide_div_needed）
fn wide_binary(w: *World, op: hir.BinOp, lhs: *types.Type, rhs: *types.Type) void {
    if (w.wide_div_needed) return;
    const t = types.scalar_of(lhs);
    if (!t.is_int()) return;
    const bits = t.data.int.bits;
    if (op != .mul and op != .mul_wrap and op != .div and op != .rem and op != .shl and op != .shr) return;
    if (op == .mul or op == .mul_wrap) return;
    if (op == .div or op == .rem) {
        if (bits > 64 or (bits > 32 and w.opts.target.arch == .i686)) w.wide_div_needed = true; // i686：64 位的也调 __udivdi3 这些
    } else if (w.opts.release and bits & (bits - 1) != 0) {
        const count = types.scalar_of(rhs);
        if (bits > 64 or (count.is_int() and count.data.int.bits > 64)) w.wide_div_needed = true;
    }
}

// 整数和浮点之间转的：65～128 位的整数 LLVM 调 __floattidf、__fixdfti 这些（wide_div_needed 那组，std 的 soft_int_abi 给）
fn wide_cast(w: *World, kind: hir.CastKind, from: *types.Type, to: *types.Type) void {
    const it = switch (kind) {
        .int_to_float => from,
        .float_to_int => to,
        else => return,
    };
    const s = types.scalar_of(it);
    if (!s.is_int()) return;
    const bits = s.data.int.bits;
    if (bits > 64 and bits <= 128) w.wide_div_needed = true;
}

fn walk_expr(k: *const Walk, e: *hir.Expr) void {
    note_foreign(k, e.span);
    switch (e.data) {
        .binary => |b| wide_binary(k.w, b.op, b.lhs.ty, b.rhs.ty),
        .cast => |c| wide_cast(k.w, c.kind, c.value.ty, e.ty),
        .intrinsic => |it| {
            if (it.op == .div_fix) k.w.wide_div_needed = true;
        },
        .call => |c| use_fn(k, c.callee),
        .make_closure => |m| use_fn(k, m.func),
        .fn_ref => |f| use_fn(k, f),
        .make_iface => |m| {
            for f in m.slots {
                if (f) |x| use_fn(k, x);
            }
        },
        .global => |g| {
            if (k.from) |u| {
                if (g.unit != u) g.used_outside = true;
            }
            if (k.globals and !k.w.reached_globals.contains(g)) { // 常量里可能放着函数的地址
                k.w.reached_globals.put(k.w.a, g);
                if (g.init) |x| {
                    var own = k.*; // 初值是那个全局变量所在的模块的代码
                    own.from = g.unit;
                    own.owner = null;
                    walk_expr(&own, x);
                }
            }
        },
        .stmt_expr => |x| walk_block(k, x.body),
        else => {},
    }
    hir.each_child(e, |c| => walk_expr(k, c));
}

// ---------------------------------------------------------------- 地址逃逸（S031）

// 记下的一处逃逸：在哪个函数里、交到哪（key：空是返回，g: 全局，p: 经指针参数到的调用方的内存）
pub const Escape = struct {
    func: *hir.Function,
    key: []const u8,
    at: Span,
    decl: ?Span,
    message: []const u8,
    name: []const u8,
    note: []const u8 = "" // decl 那里说的话；不写是“'名字' is declared here”
};

// 值指着这个函数里的哪个局部变量（或者按值传的参数）的存储：&x、&x.f、&arr[i]、局部数组的切片、含这些的结构体 / 数组 / 可选 / 联合、
// 借了局部的接口值、上下文在栈上的 lambda、初值是这些的局部变量；都不是给 null
pub fn escaping_local(e: *hir.Expr) ?*const hir.Local {
    switch (e.data) {
        .addr_of => |p| return place_local(p) ?? behind(p),
        .slice => |sl| return if (sl.base.ty.data == .array) place_local(sl.base) ?? behind(sl.base)
            else escaping_local(sl.base), // 数组的位置：它的存储；指针 / 切片：跟着它
        .opt_value => |o| return escaping_local(o.opt), // const o: ?*T = &x; return o.!;
        .err_value => |x| return escaping_local(x), // try fmt.buf_print(&buf, …)
        .field => |f| return if (carries_address(e.ty)) kept_in(f.base, f.index as i32) else null, // h.p、t.0
        .index => |x| return if (x.base.ty.data == .array and carries_address(e.ty))
            kept_in(x.base, (hir.const_int(x.index) ?? -2) as i32) else null,
        .cast => |c| return escaping_local(c.value), // *T → *const T、&arr → []T、→ *anyopaque
        .opt_wrap => |x| return escaping_local(x),
        .err_wrap_ok => |x| return if (x) |v| escaping_local(v) else null, // 返回 !T 的函数里 return &x;（2027-01-01 才查到：表达式 × 位置扫出来的）
        .make_iface => |m| return escaping_local(m.ptr),
        .union_init => |u| return if (u.payload) |p| escaping_local(p) else null,
        .stmt_expr => |x| return if (x.value) |v| escaping_local(v) else null,
        .if_expr => |x| return escaping_local(x.then) ?? escaping_local(x.otherwise), // 哪一支走到都悬空
        .struct_init, .array_init => |xs| {
            for x in xs {
                if (escaping_local(x)) |l| return l;
            }
            return null;
        },
        .make_closure => |m| return if (m.ctx) |c| escaping_local(c) else null,
        .local => |l| return l.points_to,
        .call => |c| { // 查询值借着造它的调用的实参（hir.Keeps）
            if (c.keeps == .none) return if (kept_closure(e)) |k| k.ctx else null;
            for a in c.args {
                if (if (c.keeps == .all) escaping_local(a) else borrowed_by(a)) |l| return l;
            }
            return null;
        },
        else => return null,
    }
}

// 值里装着的、上下文在栈上的 lambda：上下文是哪个局部变量，lambda 是什么函数类型
const KeptClosure = struct { ctx: *const hir.Local, ty: *Type };

// seq.items(xs).map(|x| => x + k)：调用按值给回来的东西里装着和实参一样类型的函数值，就是把那个 lambda 留在里面了；一层套一层的
// （….map(f).filter(g)）照样。指针后面的不看（那边的内存不是它的）
fn kept_closure(e: *hir.Expr) ?KeptClosure {
    switch (e.data) {
        .make_closure => |m| {
            const ctx = m.ctx ?? return null;
            return .{ .ctx = escaping_local(ctx) ?? return null, .ty = e.ty };
        },
        .cast => |c| return kept_closure(c.value),
        .opt_wrap => |x| return kept_closure(x),
        .err_wrap_ok => |x| return if (x) |v| kept_closure(v) else null,
        .stmt_expr => |x| return if (x.value) |v| kept_closure(v) else null, // 先放好上下文，再造
        .local => |l| {
            const ctx = l.points_to ?? return null;
            if (!ctx.hidden) return null;
            return .{ .ctx, .ty = if (l.ty.data == .closure) l.ty else first_closure(l.ty) ?? return null };
        },
        .call => |c| {
            if (e.ty.data != .struct_) return null;
            for a in c.args {
                const k = kept_closure(a) ?? continue;
                if (holds(e.ty, k.ty)) return k;
            }
            return null;
        },
        else => return null,
    }
}

fn through_call(e: *const hir.Expr) bool {
    return switch (e.data) {
        .call => true,
        .cast => |c| through_call(c.value),
        .opt_wrap => |x| through_call(x),
        .err_wrap_ok => |x| if (x) |v| through_call(v) else false,
        .stmt_expr => |x| if (x.value) |v| through_call(v) else false,
        .local => |l| l.ty.data != .closure,
        else => false,
    };
}

// t 的值里（字段、可空、数组，不经指针）有没有 inner 类型的
fn holds(t: *Type, inner: *Type) bool {
    if (t == inner) return true;
    return switch (t.data) {
        .struct_ => |s| s.fields.items.any(|f| => holds(f.ty, inner)),
        .optional => |x| holds(x, inner),
        .array => |a| holds(a.elem, inner),
        else => false,
    };
}

fn first_closure(t: *Type) ?*Type {
    switch (t.data) {
        .closure => return t,
        .struct_ => |s| { for f in s.fields.items { if (first_closure(f.ty)) |c| return c; } },
        .optional => |x| return first_closure(x),
        .array => |a| return first_closure(a.elem),
        else => {}
    }
    return null;
}

// 实参是借着局部的值（存着地址的局部变量、它的地址、另一个留着实参的调用）：它借的那个局部变量。
// 实参自己是临时值的地址（q.where_keys(a, &.{k})：被调的函数拷走了）不算
fn borrowed_by(a: *hir.Expr) ?*const hir.Local {
    switch (a.data) {
        .local => |l| return l.points_to,
        .addr_of => |p| return if (place_local(p)) |l| l.points_to else null,
        .cast => |c| return borrowed_by(c.value),
        .call => return escaping_local(a),
        else => return null,
    }
}

// 位置要经一个地址才到得了（p.f、xs[i].name、w[0]）：那个地址指着哪个局部的存储。const xs = arr[0..]; return &xs[1];
fn behind(p: *hir.Expr) ?*const hir.Local {
    return switch (p.data) {
        .deref => |d| escaping_local(d),
        .index => |i| if (i.base.ty.data in .{ .slice, .pointer }) escaping_local(i.base) else behind(i.base),
        .field => |f| if (f.base.ty.data == .pointer) escaping_local(f.base) else behind(f.base),
        .payload => |pl| behind(pl.base),
        .opt_value => |o| behind(o.opt),
        else => null
    };
}

// 值 v 的第 index 格里存着的地址指着哪个局部变量（const h = Holder{ .p = &x }; 的 h.p、t.0、ps[1]）；看不出是 null
fn kept_in(v: *hir.Expr, index: i32) ?*const hir.Local {
    if (initial(v, index)) |x| {
        if (x.data is .local l) if (l.is_mut) return null; // 放进去以后 l 又改过没有，这里不知道
        return escaping_local(x);
    }
    const l = if (v.data is .local x) x else return null;
    const of = l.points_to ?? return null;
    return if (l.points_field == index or l.points_field == -1 and holders(l.ty) == 1) of else null;
}

/// h.p、t.0、ps[1]，h 是初值写在那里的 const：那一格放的是哪个式子；看不出是 null
pub fn part_of(e: *hir.Expr) ?*hir.Expr {
    return if (e.data is .field f and f.base.ty.data != .pointer) initial(f.base, f.index as i32) else null;
}

// 初值写在那里的（const）：第 index 格是哪个式子
fn initial(v: *hir.Expr, index: i32) ?*hir.Expr {
    switch (v.data) {
        .struct_init, .array_init => |xs| return if (index >= 0 and index < xs.len as i32) xs[index as usize] else null,
        .local => |l| return if (l.init) |init| initial(init, index) else null,
        .cast => |c| return initial(c.value, index),
        .field => |f| {
            if (f.base.ty.data == .pointer) return null;
            const own = initial(f.base, f.index as i32) ?? return null;
            return initial(own, index);
        },
        else => return null
    }
}

/// 这种类型的值里有没有地址（holds_address 把结构体一概算有，这里看到字段）
pub fn carries_address(t: *const Type) bool {
    return switch (t.data) {
        .pointer, .slice, .closure, .interface_ => true,
        .optional => |x| carries_address(x),
        .error_union => |x| carries_address(x.payload),
        .array => |x| carries_address(x.elem),
        .struct_ => holders(t) != 0,
        .union_ => |u| u.variants.items.any(|v| => carries_address(v.payload)),
        else => false
    };
}

// 结构体有几个字段里有地址
fn holders(t: *const Type) usize {
    return if (t.data is .struct_ x) x.fields.items.count_where(|f| => carries_address(f.ty)) else 0;
}

// 位置的根是这个函数的局部变量（经字段、数组的元素、向量的分量；经指针、切片的就不是了）：给出那个变量
pub fn place_local(p: *hir.Expr) ?*hir.Local {
    return switch (p.data) {
        .local => |l| l,
        .field => |f| place_local(f.base),
        .index => |i| if (i.base.ty.data == .array or i.base.ty.data == .vector) place_local(i.base) else null,
        .payload => |pl| place_local(pl.base),
        .opt_value => |o| place_local(o.opt),
        else => null,
    };
}

/// 位置在哪个局部变量拿着的切片里（xs[i]、list.items[i].f，经 for *r in xs、const r = &xs[i] 的 r 到的也算）：存进去的地址，
/// 之后从那个变量读得到。参数不算（存进去的那一处就查了，check_escape）
pub fn held_by(p: *hir.Expr) ?*hir.Local {
    const l = switch (p.data) {
        .field => |f| if (f.base.ty.data == .pointer) element_holder(f.base) else held_by(f.base),
        .index => |i| if (i.base.ty.data == .array or i.base.ty.data == .vector) held_by(i.base)
            else if (i.base.ty.data == .slice) place_local(i.base)
            else null,
        .payload => |pl| held_by(pl.base),
        .opt_value => |o| held_by(o.opt),
        .deref => |d| element_holder(d),
        else => null,
    } ?? return null;
    return if (l.is_param) null else l;
}

/// 指针指着的是哪个局部变量拿着的切片的元素
pub fn element_holder(p: *hir.Expr) ?*hir.Local {
    return switch (p.data) {
        .local => |l| l.element_of,
        .addr_of => |x| held_by(x),
        .cast => |c| element_holder(c.value),
        else => null,
    };
}

/// 位置是经哪个局部变量里存着的地址到的（p.* = …、ids[0] = …、h.p.* = …）：那个变量，和读的是它的哪个字段
/// （-1 变量自己，≥0 直接的字段，-2 更里面的）；写的是变量自己的存储、或者说不清的是 null
pub const Through = struct { l: *hir.Local, field: i32 };

pub fn reached_through(p: *hir.Expr) ?Through {
    return switch (p.data) {
        .field => |f| if (f.base.ty.data == .pointer) read_from(f.base) else reached_through(f.base),
        .index => |i| if (i.base.ty.data == .array or i.base.ty.data == .vector) reached_through(i.base)
            else read_from(i.base),
        .payload => |pl| reached_through(pl.base),
        .opt_value => |o| reached_through(o.opt),
        .deref => |d| read_from(d),
        else => null,
    };
}

// 读的这个值（指针、切片）是哪个局部变量里的
fn read_from(e: *hir.Expr) ?Through {
    switch (e.data) {
        .local => |l| return .{ .l, .field = -1 },
        .cast => |c| return read_from(c.value),
        .opt_value => |o| return read_from(o.opt),
        .field => |f| {
            if (f.base.data == .local) return .{ .l = f.base.data.local, .field = f.index as i32 };
        },
        else => {},
    }
    const l = place_local(e) ?? return null;
    return .{ .l, .field = -2 };
}

// 赋值的目标在不在这个函数外面、在哪：全局（g:）或者经指针 / 切片参数到的调用方的内存（p:），加上字段路径；
// 都不是（局部的、经局部指针的）给空
pub fn escape_key(b: *Body, t0: *hir.Expr) []const u8 {
    var parts = List([]const u8).init(b.al()); // 从外往里
    defer parts.deinit();
    var t = t0;
    while (true) {
        switch (t.data) {
            .field => |f| {
                parts.push(fmt.alloc_print(b.al(), $".{f.index}"));
                t = f.base;
            },
            .index => |i| {
                parts.push("[]");
                t = i.base;
            },
            .deref => |d| {
                parts.push("*");
                t = d;
            },
            .payload => |pl| {
                parts.push(fmt.alloc_print(b.al(), $"|{pl.variant}"));
                t = pl.base;
            },
            else => break,
        }
    }
    var path = List(u8).init(b.al());
    defer path.deinit();
    var i = parts.items.len;
    while (i > 0) {
        i -= 1;
        path.append_slice(parts.items[i]);
    }
    const p = path.items;
    switch (t.data) {
        .global => |g| return fmt.alloc_print(b.al(), $"g:{g.symbol}{p}"),
        .local => |l| {
            const via = p.starts_with("*") or p.starts_with("[]");
            if (l.is_param and via and (l.ty.data == .pointer or l.ty.data == .slice))
                return fmt.alloc_print(b.al(), $"p:{l.param_index}{p}");
            return "";
        },
        else => return "",
    }
}

// 局部的地址交出这个函数（返回：target 为空；存进全局 / 调用方的内存）：先记下（report_escapes 只报运行时走得到的函数里的）；
// 给同一个地方赋了不是局部地址的值就撤掉
pub fn check_escape(b: *Body, v: *hir.Expr, at: ast.Span, target: ?*hir.Expr) void {
    const w = b.x.c.w;
    const func = b.func ?? return;
    if (b.paste != null or b.ct_block_depth > 0 or in_type_fn(b) or w.escapes_reported) return; // 贴进来的照 fn 自己的定义查过
    var key: []const u8 = "";
    if (target != null) {
        key = escape_key(b, target);
        if (key.len == 0) return;
    }
    if (key.len != 0) lent.replaced(b, key);
    const l = escaping_local(v);
    if (l == null) {
        if (b.plain_defer_depth == 0 and !b.restores.items.contains(key)) lent.handed_out(b, v, key, at);
        if (key.len == 0) return;
        if (b.plain_defer_depth > 0) b.defer_keys.push(b.al(), key); // defer 里恢复：之后的暂存不算逃逸
        var kept: usize = 0;
        for e in w.escapes.items {
            if (e.func == func and e.key == key) continue;
            w.escapes.items[kept] = e;
            kept += 1;
        }
        w.escapes.items = w.escapes.items[0..kept];
        return;
    }
    for k in b.restores.items {
        if (k == key) return; // 作用域里的 defer 离开时会换成非局部的值
    }
    if (is_query_type(b, v.ty)) { // 查询值：它的参数、连接的源、子查询都在写这条链的函数里
        const where_to = if (target != null) "be stored outside it" else "be returned";
        w.escapes.push(w.a, .{
            .func,
            .key,
            .at = b.at(at),
            .decl = null,
            .message = fmt.alloc_print(
                w.a,
                $"a query lives in the function that wrote it (its parameters and sources are on this function's stack), so it can't {where_to}: run it here and return the rows; to share a projection declare a view (query.view), to share a condition write a function"
            ),
            .name = l.name
        });
        return;
    }
    const kind = if (l.is_param) "parameter" else "local variable";
    const temp = l.hidden and l.name in .{ "__lit", "__elems", "__whole" }; // &T{ … }、&.{ … } 放在栈上的临时值（exprs.typed_literal_addr 这些）
    const what = if (temp) "this points at a temporary ('&T{ … }', '&f()' and 'f()[a..b]' are on this function's stack)"
        else if (l.hidden and !temp and through_call(v))
        "this keeps a lambda that uses variables of this function (they're looked at only when it runs)"
        else if (l.hidden) "this lambda uses variables of this function (its context is on the stack)"
        else fmt.alloc_print(b.al(), $"this points into '{l.name}', a {kind} of this function");
    const why = if (target != null) ", so it can't be stored outside this function's frame (it's gone when the function returns)"
        else ", so it can't be returned (it's gone when the function returns)";
    const fix = if (temp) "; declare it as a 'const' outside the function (or write '&.{ … }' where a '[]const T' is expected: constant elements make constant data)"
        else if (l.hidden
            and through_call(v)) "; finish it here (collect, sum, …), write a loop, or keep the values with '#fn_box'"
        else if (l.hidden) "; keep the values with '#fn_box'"
        else "";
    w.escapes.push(w.a, .{
        .func,
        .key,
        .at = b.at(at),
        .decl = if (l.hidden) null else l.span,
        .message = fmt.alloc_print(w.a, $"{what}{why}{fix}"),
        .name = l.name
    });
}

/// 运行时走得到的函数：从 pub / export 的、main、测试出发，沿着体里用到的函数走
pub fn runtime_live(w: *World) Set(*hir.Function) {
    var live: Set(*hir.Function) = .{};
    var work = List(*hir.Function).init(w.a);
    defer work.deinit();
    for f in w.functions.items {
        const root = f.is_export or f.decl.is_pub or f.decl.name == "main" or f.test_decl != null;
        if (root and live.put(w.a, f)) work.push(f);
    }
    while (work.pop()) |f| {
        for g in f.uses.items {
            if (live.put(w.a, g)) work.push(g);
        }
    }
    return live;
}

// 查完所有函数体以后报记下的逃逸；编译期求值时跑过、运行时又走不到的（从 pub / export 的、main、测试走调用和函数值）不报——
// 编译期解析 DSL 的函数返回局部数组的切片在编译期是常量。走得到的按 reach 记下的 Function.uses 算（不再把所有的体走一遍）
pub fn report_escapes(w: *World) void {
    w.escapes_reported = true;
    if (w.escapes.items.len == 0) return;
    // 运行时走不走得到只对编译期跑过的函数要紧：没有这样的就不算
    const asked = w.escapes.items.any(|e| => e.func.ct_called and !compile_time_sig(e.func));
    var live: Set(*hir.Function) = if (asked) runtime_live(w) else .{};
    defer live.deinit(w.a);
    for e in w.escapes.items {
        if (compile_time_sig(e.func)) continue; // 签名里只有编译期类型：只在编译期跑，返回的局部在编译期是常量
        if (e.func.ct_called and !live.contains(e.func)) continue;
        w.add(.error_, "S031", e.at, e.message);
        if (e.decl) |d|
            w.note(d, if (e.note.len != 0) e.note else fmt.alloc_print(w.a, $"'{e.name}' is declared here"));
    }
    w.escapes.items = w.escapes.items[0..0];
}

fn is_gpu_entry(f: *const hir.Function) bool {
    return f.kernel != null or f.stage != 0;
}

// GPU 的模块（syntax.md 第 19.2 节）：生成只要从 @kernel 走得到的函数——std 里查过体的别的函数、全局变量不生成
// （它们用的写法 Vulkan 的 SPIR-V 不收：字符串常量、threadlocal、调运行时）
pub fn gpu_live(w: *World) void {
    var work = List(*hir.Function).init(w.a);
    const walk = Walk{ .w, .visit = |f| => {
        if (!w.gpu_live.contains(f)) {
            w.gpu_live.put(w.a, f);
            work.push(f);
        }
    } };
    // 要编的那个文件自己有入口时，只有它们是入口：同一个文件夹里别的着色器各编各的，名字一样（vs、fs）也不碍事。
    // 自己没有入口的（只管把几个计算核凑到一起）照旧算上带进来的每一个（2026-12-26 自己定的）
    var own = false;
    for f in w.functions.items { own = own or (f.unit == 0 and is_gpu_entry(f)); }
    for f in w.functions.items {
        if (!is_gpu_entry(f)) continue;
        if (own and f.unit != 0) {
            f.kernel = null;
            f.stage = 0;
            continue;
        }
        walk.visit(f);
    }
    while (work.pop()) |f| {
        if (f.body) |bd| walk_block(&walk, bd);
    }
    work.deinit();
}
