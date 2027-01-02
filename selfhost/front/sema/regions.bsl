//*
区里的内存（safety.md 的 S106）：从一起放掉的分配器（mem.Arena、mem.FixedBuffer）要来的，不用一个个 deinit——容器全用它要内存、自己又只有内存
要放的，不报“有 deinit 却没放”。

    var arena = mem.Arena.init(a);   defer arena.deinit();
    const al = arena.allocator();
    var xs: RawList(u32) = .{};      // 没有 deinit 也不报：下面只用 al
    xs.push(al, 1);

认得出是区里的：Arena / FixedBuffer 的 allocator()，存着它的 const，标了 @arena 的字段、参数、返回分配器的函数。
带着一个 @arena 分配器的上下文（界面库的 Cx）和 &xs 一起交出去，也算拿区里的（2026-12-26）：walk(c, tree, &xs)。
和区的分配器放进同一个结构体的也算（2026-12-30）：Build{ .a = al, .state = &state }。
同一个变量也拿别的分配器要过内存、或者类型里还有不是内存的（文件、线程）：照旧报。
*//
import std.core.fmt;
import std.core.collections.{RawList};
import basalt.syntax.ast;
import .hir;
import .types.{Type};
import .attributes.{has_attr};
import .body.{Body};
import .calls.{mem_allocator};
import .checker.{Span, World};

/// 类型的声明是不是标准库里那几个“一起放掉的”：它们的 allocator() 给的是区的分配器
pub fn region_type(w: *const World, t: *Type) bool {
    const nd = t.named() ?? return false;
    return nd.display in .{ "Arena", "FixedBuffer" } and w.prog.units.items[nd.unit].prefix.starts_with("std.core.mem");
}

/// 这个表达式给的分配器是不是区的
pub fn from_arena(b: *Body, e: *hir.Expr) bool {
    const w = b.x.c.w;
    return switch (e.data) {
        .local => |l| l.arena,
        .call => |c| c.callee.arena,
        .cast => |c| from_arena(b, c.value),
        .deref => if (b.captured_source(e)) |l| l.arena else false, // lambda 里用外面的
        .field => |f| {
            const t = if (f.base.ty.data == .pointer) f.base.ty.data.pointer.elem else f.base.ty;
            return t.data == .struct_ and t.data.struct_.fields.items[f.index as usize].arena;
        },
        .make_iface => |m| m.ptr.ty.data == .pointer and region_type(w, m.ptr.ty.data.pointer.elem), // &arena as Allocator
        else => false,
    };
}

/// 给的是一份份放的分配器（从它要的不放就漏了）：标准库里给一个分配器、又不是区的那几个（mem.c_allocator()、heap.gpa()、
/// testing.allocator()）。自己写的、存在字段里的看不出来
pub fn frees_each(b: *Body, e: *hir.Expr) bool {
    return switch (e.data) {
        .local => |l| l.plain,
        .cast => |c| frees_each(b, c.value),
        .deref => if (b.captured_source(e)) |l| l.plain else false,
        .call => |c| c.callee.owner == null and !c.callee.arena and e.ty == mem_allocator(b.x.c.w)
            and b.x.c.w.prog.units.items[c.callee.unit].prefix.starts_with("std."),
        else => false,
    };
}

// 说给人看的：const a = mem.c_allocator(); 以后传 a，写的是 mem.c_allocator()
fn written(e: *const hir.Expr) Span { return if (e.data is .local l) (if (l.init) |x| x.span else e.span) else e.span; }

// 这个地方是哪个局部变量的（自己、它的字段 path.commands）；别的给 null
fn local_of(b: *Body, e0: *hir.Expr) ?*hir.Local {
    var e = e0;
    while (e.data is .field f) e = f.base;
    return if (e.data == .local) e.data.local else b.captured_source(e); // lambda 里用外面的
}

/// 查完一次调用：在一个局部变量上调的方法，拿哪种分配器给它要的内存
pub fn note_call(b: *Body, e: *hir.Expr) void {
    if (e.data == .stmt_expr) {
        if (e.data.stmt_expr.value) |v| note_call(b, v);
        return;
    }
    if (e.data != .call) return;
    const w = b.x.c.w;
    const args = e.data.call.args;
    if (b.frame != null and b.func != null) for x in args { // lambda 里拿外面一个结构体的字段要内存：mem.dupe(s.a, …)
        if (x.ty != mem_allocator(w) or x.data != .field) continue;
        const base = x.data.field.base;
        const t = if (base.ty.data is .pointer p) p.elem else base.ty;
        if (t.data == .struct_ and reaches_out(b, base))
            b.func.outer_fields.push(b.al(), .{ .t, .index = x.data.field.index, .at = x.span });
    };
    if (args.len < 2) return;
    for given in args[1..] { // fill(al, &xs)：交出去让人往里放的，也是拿这次给的分配器要
        const x = if (given.data is .opt_wrap inner) inner else given; // 参数是 ?*RawList 的
        if (x.data != .addr_of) continue;
        const l = local_of(b, x.data.addr_of) ?? continue;
        feed(b, l, args);
        if (!l.fed_other) for y in args { l.fed_arena = l.fed_arena or carries_region(w, y.ty); }
    }
    const self = if (args[0].data is .addr_of x) x else args[0];
    const l = local_of(b, self) ?? return; // path.commands.push(al, …)：算在 path 头上
    feed(b, l, args[1..]);
}

/// 查完一个局部变量的初值：List(T).init(a)、try process.args(a)、Doc{ .a = a }
pub fn note_init(b: *Body, l: *hir.Local, init: *hir.Expr) void {
    switch (init.data) {
        .call => |c| feed(b, l, c.args),
        .struct_init => |xs| feed(b, l, xs),
        .cast => |c| note_init(b, l, c.value),
        .stmt_expr => |x| { // try f(…)、f(…) catch …：先存进一个隐藏的变量
            if (x.body.stmts.items.len == 0) return;
            const first = x.body.stmts.items[0];
            if (first.data == .var_) if (first.data.var_.init) |i| note_init(b, l, i);
        },
        else => {},
    }
}

// 带着区的分配器的上下文：（指向）一个结构体，里面有标了 @arena 的分配器字段
fn carries_region(w: *World, t: *Type) bool {
    const own = if (t.data is .pointer p) p.elem else t;
    if (own.data != .struct_) return false;
    const want = mem_allocator(w);
    for f in own.data.struct_.fields.items { if (f.arena and f.ty == want) return true; }
    return false;
}

fn feed(b: *Body, l: *hir.Local, xs: []const *hir.Expr) void {
    const w = b.x.c.w;
    const want = mem_allocator(w) ?? return;
    for x in xs {
        if (x.ty != want) continue;
        if (from_arena(b, x)) {
            l.fed_arena = true;
            continue;
        }
        l.fed_other = true;
        l.fed_plain = l.fed_plain or frees_each(b, x);
        if (l.fed_param == null) if (local_of(b, x)) |from| { if (from.depth == 0) l.fed_param = from; };
        if (x.data is .field f) {
            const owner = if (f.base.ty.data is .pointer p) p.elem else f.base.ty;
            if (owner.data == .struct_ and owner.data.struct_.named.unit == l.span.unit) // 写在这个文件里的才说得上改它
                l.fed_field = owner.data.struct_.fields.items[f.index as usize].span;
        }
    }
}

// 从 lambda 捕获的变量走到的地方：s.a、(*s).x[i].y
fn reaches_out(b: *Body, e0: *hir.Expr) bool {
    var e = e0;
    while (true) {
        if (b.captured_source(e) != null) return true;
        e = switch (e.data) { .field => |f| f.base, .deref => |x| x, .index => |x| x.base, else => return false };
    }
}

/// 结构体的字段里放了区的分配器：记在字段上
pub fn note_fields(b: *Body, t: *Type, values: []const *hir.Expr) void {
    const want = mem_allocator(b.x.c.w) ?? return;
    for v, i in values, [0..) {
        if (v.ty != want or i >= t.data.struct_.fields.items.len) continue;
        const f = &t.data.struct_.fields.items[i];
        if (!from_arena(b, v)) continue;
        if (f.fed == null and !f.arena) f.fed = v.span;
        // .{ .a, .state = &state }：和区的分配器一起放进一个结构体的，以后都照它要内存
        for x in values { if (x.data is .addr_of to) if (local_of(b, to)) |l| l.fed_arena = true; }
    }
}

/// 几个线程一起跑的 lambda 里拿 s.a（外面一个结构体的字段）、拿 a（外面那个函数的参数）要内存，而别处放进去、传进来的
/// 是区的分配器（S121）。给的、用的常常在两个函数里，哪个先查不一定：都查完了再对
pub fn check_shared(w: *World) void {
    for u in w.parallel_fields.items {
        const f = &u.t.data.struct_.fields.items[u.index as usize];
        shared(
            w, u.at, w.mods[u.at.unit].span_text(u.at), if (f.arena) null else f.fed ?? continue,
            "the arena is put in here"
        );
    }
    for u in w.parallel_params.items {
        shared(w, u.at, u.l.name, u.l.given_region ?? continue, "the arena is handed over here");
    }
}

fn shared(w: *World, at: Span, what: []const u8, from: ?Span, how: []const u8) void {
    const c = &w.mods[at.unit];
    c.warn(
        "S121", at,
        fmt.alloc_print(
            w.a,
            $"'{what}' is one arena's memory used by all the threads this runs on, and an Arena has no lock (two of them allocating at once get the same bytes): use an arena of the thread's own, or a 'heap.gpa()'"
        )
    );
    if (from) |x| c.note(x, how);
}

/// 交给好几个线程同时用的区（S121）：Arena 不加锁，两个线程一起要内存会切到同一段。看得准的两种——循环里起线程、起任务，
/// 循环外面那块区当参数、当捕获交过去；parallel_for 的 lambda 里用外面那块区。一个线程拿着自己的一块区不管
pub fn shared_between_threads(b: *Body, func: *const hir.Function, args: []const *hir.Expr, at: ast.Span) void {
    const w = b.x.c.w;
    if (!w.prog.units.items[func.unit].prefix.starts_with("std.thread")) return;
    const all_at_once = func.decl.name.contains("parallel_"); // parallel_for、try_parallel_map……
    if (!all_at_once and (!func.runs_later or b.loops.items.len == 0)) return;
    const outside: u32 = if (all_at_once) 0xffff_ffff else b.loops.items[^1].outside;
    if (!all_at_once and func.owner != null and args.len != 0) { // 组是这一轮的：这一轮就等完，没有同时
        if (local_of(b, if (args[0].data is .addr_of x) x else args[0])) |g| { if (g.depth > outside) return; }
    }
    if (all_at_once) for e in args {
        const m = closure_in(e) ?? continue;
        for u in m.outer_fields.items { if (!in_lock(b, m, u.at)) w.parallel_fields.push(w.a, u); }
        for l in m.captured {
            if (l.is_param and !l.arena and l.ty == mem_allocator(w) and !only_locked(b, m, l.name))
                w.parallel_params.push(w.a, .{ .l, .at = b.at(at) });
        }
    };
    for e in args {
        if (e.ty == mem_allocator(w)) continue; // spawn 自己要内存的那个：在这边用，不交过去
        const l = region_in(b, e, outside) ?? continue;
        const each = if (all_at_once) "the threads this runs on" else "every thread this loop starts";
        const text = fmt.alloc_print(
            b.al(),
            $"'{l.name}' is one arena's memory handed to {each}, and an Arena has no lock (two of them allocating at once get the same bytes): make one per thread, 'var own = mem.Arena.init(heap.gpa());' inside, or hand over 'heap.gpa()'"
        );
        if (all_at_once) warn(b, "S121", at, $"{text}") // 回来以前都跑完了：结果存不存起来都一样
        else warn_unless_waited(b, "S121", at, $"{text}");
        return;
    }
}

// lambda f 里拿着锁的几段：var g = m.lock(); defer g.deinit(); 以后、到那个块的末尾
fn locked_parts(b: *Body, f: *const hir.Function, nodes: *RawList(*ast.Node), out: *RawList(ast.Span)) void {
    ast.walk(b.al(), f.decl.body ?? return, nodes);
    for n in nodes.items {
        const stmts = if (n.data is .block x) x.stmts else continue;
        for s, i in stmts, [1..) {
            const v = if (s.data is .var_decl x) x else continue;
            const call = if (v.value) |x| (if (x.data is .call c) c else continue) else continue;
            if (!(call.callee.data is .field took and took.name in .{ "lock", "write" }) or i >= stmts.len) continue;
            const freed = b.x.c.span_text(b.at(stmts[i].span));
            if (stmts[i].data == .defer_stmt and freed.contains(v.name) and freed.contains("deinit"))
                out.push(b.al(), .{ .begin = s.span.end, .end = n.span.end });
        }
    }
}

// f 里叫 name 的全用在拿着锁的时候：几个线程轮着来，不是同时
fn only_locked(b: *Body, f: *const hir.Function, name: []const u8) bool {
    var nodes: RawList(*ast.Node) = .{};
    defer nodes.deinit(b.al());
    var held: RawList(ast.Span) = .{};
    defer held.deinit(b.al());
    locked_parts(b, f, &nodes, &held);
    if (held.items.len == 0) return false;
    for n in nodes.items {
        if (n.data is .ident x
                and x == name
                and !held.items.any(|h| => n.span.begin >= h.begin and n.span.end <= h.end))
            return false;
    }
    return true;
}

fn in_lock(b: *Body, f: *const hir.Function, at: Span) bool {
    var nodes: RawList(*ast.Node) = .{};
    defer nodes.deinit(b.al());
    var held: RawList(ast.Span) = .{};
    defer held.deinit(b.al());
    locked_parts(b, f, &nodes, &held);
    return held.items.any(|h| => at.begin >= h.begin and at.end <= h.end);
}

/// 查完一次调用：给没标 @arena 的分配器参数的是区的，记在参数上（check_shared 用）；是一份份放的、自己也是收来的，记在一起
/// （spilled.settle 用）
pub fn note_given(b: *Body, func: *const hir.Function, args: []const *hir.Expr) void {
    const want = mem_allocator(b.x.c.w) ?? return;
    for e, i in args, [0..) {
        if (e.ty != want or i >= func.params.len) continue;
        const l = func.params[i];
        if (l.arena) continue;
        if (from_arena(b, e)) {
            if (l.given_region == null) l.given_region = e.span;
            continue;
        }
        const w = b.x.c.w;
        const f = b.func ?? continue;
        if (w.shadowing != 0 or w.guessing) continue;
        const from = if (e.data is .local x) x else b.captured_source(e);
        const each = frees_each(b, e);
        if (each or (if (from) |x| x.is_param else false))
            w.given.push(w.a, .{
                .func = f,
                .to = l,
                .from = if (each) null else from,
                .at = e.span,
                .what = written(e)
            });
    }
}

// 实参是一个 lambda（可能先把捕获的存好）：它的函数
fn closure_in(e: *hir.Expr) ?*hir.Function {
    return switch (e.data) {
        .make_closure => |m| m.func,
        .cast => |c| closure_in(c.value),
        .stmt_expr => |x| if (x.value) |v| closure_in(v) else null,
        else => null,
    };
}

// e 里（.{ a, x } 的一项、lambda 捕获的）声明在第 outside 层以外的区：给拿着它的那个局部变量
fn region_in(b: *Body, e: *hir.Expr, outside: u32) ?*hir.Local {
    switch (e.data) {
        .cast => |c| return region_in(b, c.value, outside),
        .stmt_expr => |x| return if (x.value) |v| region_in(b, v, outside) else null,
        .struct_init => |xs| {
            for x in xs {
                if (x.data != .struct_init and x.ty != mem_allocator(b.x.c.w)) continue;
                if (region_in(b, x, outside)) |l| return l;
            }
            return null;
        },
        .make_closure => |m| {
            for l in m.func.captured {
                if (l.depth <= outside and (l.arena or region_type(b.x.c.w, l.ty)) and !only_locked(b, m.func, l.name))
                    return l;
            }
            return null;
        },
        .call => |c| { // arena.allocator() 直接写在里面
            if (!c.callee.arena or c.args.len == 0) return null;
            const l = local_of(b, if (c.args[0].data is .addr_of x) x else c.args[0]) ?? return null;
            return if (l.depth <= outside) l else null;
        },
        else => {
            if (!from_arena(b, e)) return null;
            const l = local_of(b, e) ?? return null;
            return if (l.depth <= outside) l else null;
        }
    }
}

/// 有 deinit 的局部变量没放也不要紧：内存全在区里，也只有内存要放
pub fn in_region(b: *Body, l: *const hir.Local) bool {
    return l.fed_arena and !l.fed_other and only_memory(b.x.c.w, l.ty);
}

// 放它就是放内存：std.core 里的（容器、文本、JSON……，那里没有系统的句柄），deinit 收分配器的，deinit 上标了 @arena 的；
// 按值放在里面的也都要是这样
pub fn only_memory(w: *World, t: *Type) bool {
    switch (t.data) {
        .optional => |x| return only_memory(w, x),
        .array => |x| return only_memory(w, x.elem),
        .struct_ => {},
        else => return true,
    }
    const nd = t.named() ?? return true;
    if (w.prog.units.items[nd.unit].prefix.starts_with("std.core.")) return true;
    if (nd.methods.get("deinit")) |f| {
        if (has_attr(f.decl.attrs, "arena")) return true;
        if (!takes_allocator(f.decl) and !only_frees(w, t, f.decl)) return false;
    }
    for f in t.data.struct_.fields.items { if (!only_memory(w, f.ty)) return false; }
    return true;
}

// deinit 照写法就看得出只还内存：只调 mem.free / mem.destroy 和自己字段的 deinit，那些字段也只有内存（2027-01-01 自己定的：
// 原来要在 deinit 上再标一个 @arena，光标分配器那头不管用，提示也没说）。一次都没还过、有别的调用和赋值的看不准，照旧报
fn only_frees(w: *World, t: *Type, d: *const ast.FnDecl) bool {
    const body = d.body ?? return false;
    if (d.params.len == 0) return false;
    const me = d.params[0].name;
    var only = true;
    var frees: u32 = 0;
    ast.visit(w.a, body, |n| => {
        const c = switch (n.data) {
            .call => |x| x,
            .assign => |x| { // self.* = undefined
                if (!(x.lhs.data is .deref to and to.data is .ident name and name == me)) only = false;
                return;
            },
            .builtin_call, .lambda => { only = false; return; },
            else => return,
        };
        const f = if (c.callee.data is .field x) x else { only = false; return; };
        frees += 1;
        if (f.name in .{ "free", "destroy" } and f.base.data is .ident) return;
        if (f.name != "deinit") { only = false; return; }
        const own = if (f.base.data is .field x) x else { only = false; return; };
        const mine = own.base.data is .ident name and name == me;
        const i = (if (mine) t.data.struct_.field_index(own.name) else null) ?? { only = false; return; };
        if (!only_memory(w, t.data.struct_.fields.items[i].ty)) only = false;
    });
    return only and frees > 0;
}

/// 这个函数收不收分配器（照声明上写的认）
pub fn takes_allocator(d: *const ast.FnDecl) bool {
    for p in d.params {
        const t = p.ty ?? continue;
        const name = switch (t.data) { .ident => |n| n, .field => |f| f.name, else => continue };
        if (name == "Allocator") return true;
    }
    return false;
}
