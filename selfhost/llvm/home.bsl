//*
返回值直接造在调用方给的地方（C++ 叫 NRVO，release 档做）：一个函数返回的总是同一个局部变量——直接返回，或者包成
可选值、错误联合，别的返回都是 null、错误——它就不另开栈槽，从声明起就放在 sret 那儿，返回时不用再整个拷一遍。

    fn play(self: *const Board, m: Move) ?Board { var b = self.*; …改 b…; return if (b.checked()) null else b; }

拷一遍本身不贵，贵的是刚一个个字段写完马上按 32 字节一块读出来：处理器转发不过去，要等写完（象棋的走法生成量到慢一成多）。
看不出差别才做：结果按“算好返回值、再跑 defer”的次序，defer 里还碰得到它的不做；errdefer 只在出错时跑，那时没人看结果，不碍事。
*//
import basalt.front.hir;
import .emit.{Emitter};

/// f 里能直接放在返回值那儿的局部变量；没有是 null
pub fn of(e: *Emitter, f: *hir.Function) ?*hir.Local {
    if (!e.opts.optimized or e.sret == null or e.opts.platform.is_gpu() or f.naked) return null;
    var home: ?*hir.Local = null;
    var fits = true;
    var defers = false;
    const first = Walk{
        .stmt = |s| => switch (s.data) {
            .return_ => |r| if (r.value) |x| { fits = fits and leaves(x, &home); },
            .scope_exit => |x| defers = defers or !x.on_error,
            else => {}
        },
        .expr = |_| => {}
    };
    first.stmts(f.body.!);
    const l = home ?? return null;
    if (!fits or l.is_param or l.align > e.align_of(l.ty) or e.cat(l.ty) != .aggregate) return null;
    var born: u32 = 0;
    var exposed = false; // 地址给出去过：defer 里可能经指针改它
    const second = Walk{
        .stmt = |s| => switch (s.data) {
            .var_ => |v| { if (v.local == l) born += 1; },
            .scope_exit => |x| { if (!x.on_error) mentions(x.action, l, &exposed); },
            else => {}
        },
        .expr = |x| => { if (x.data is .addr_of p) exposed = exposed or lives_in(p, l); }
    };
    second.stmts(f.body.!);
    return if (born == 1 and !(defers and exposed)) l else null;
}

/// 刚算出来的值里的那份交给 l：if (f()) |l|、const l = try f()、for l in 迭代器。临时的那份放好以后只有 l 用，l 就是它，不再整个拷一遍
/// （象棋的走法生成一步少拷一个棋盘，2027-01-01）。给那个临时变量；不是这种的、小的是 null
pub fn kept_in(e: *Emitter, l: *const hir.Local, init: *const hir.Expr) ?*hir.Local {
    if (!e.opts.optimized or e.opts.platform.is_gpu() or l.align > e.align_of(l.ty)) return null;
    if (e.cat(l.ty) != .aggregate or e.size_of(l.ty) <= 32) return null;
    var x = init;
    while (x.data is .stmt_expr se) x = se.value ?? return null;
    const from = switch (x.data) { .opt_value => |o| o.opt, .err_value => |r| r, else => return null };
    return if (from.data is .local t and t.once) t else null;
}

/// 返回的这个值都落在 home 上（或者是 null、错误，落在哪都行）。home 还没定的由头一个定
fn leaves(x: *const hir.Expr, home: *?*hir.Local) bool {
    switch (x.data) {
        .local => |l| {
            if (home.* != null and home.* != l) return false;
            home.* = l;
            return true;
        },
        .opt_none, .err_wrap_err, .undef => return true,
        .opt_wrap => |v| return leaves(v, home),
        .err_wrap_ok => |v| return if (v) |y| leaves(y, home) else false,
        .if_expr => |i| return leaves(i.then, home) and leaves(i.otherwise, home),
        .stmt_expr => |se| return if (se.value) |v| leaves(v, home) else false,
        else => return false,
    }
}

// 这段清理里提到 l 没有
fn mentions(s: *hir.Stmt, l: *const hir.Local, found: *bool) void {
    const w = Walk{ .stmt = |_| => {}, .expr = |x| => { if (x.data is .local y) found.* = found.* or y == l; } };
    w.one(s);
}

// x、x.a、x.a[3] 是 l 里头的；经指针的不是
fn lives_in(x: *const hir.Expr, l: *const hir.Local) bool {
    return switch (x.data) {
        .local => |y| y == l,
        .field => |f| f.base.ty.data != .pointer and lives_in(f.base, l),
        .index => |i| i.base.ty.data == .array and lives_in(i.base, l),
        else => false,
    };
}

// 走遍一段代码（套着的语句块表达式也进）
const Walk = struct {
    stmt: Fn(*hir.Stmt) void,
    expr: Fn(*hir.Expr) void,

    fn stmts(self: *const Walk, b: *hir.Block) void {
        for s in b.stmts.items { self.one(s); }
    }

    fn one(self: *const Walk, s: *hir.Stmt) void {
        self.stmt(s);
        hir.each_part(s, |x| => self.value(x), |t| => self.one(t));
    }

    fn value(self: *const Walk, x: *hir.Expr) void {
        self.expr(x);
        if (x.data is .stmt_expr se) self.stmts(se.body);
        hir.each_child(x, |c| => self.value(c));
    }
};
