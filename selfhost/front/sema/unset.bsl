//*
没赋过值就读（S131）：

    var best: f32 = undefined;
    for x in xs { best = #max(best, x); }      // 头一圈读到的是乱的

debug 档填的是 0xAA，release 档是栈上剩的东西：有时候碰巧是 0，换一处编就不对了。只说肯定的：走到这一句的每条路上都还
没赋过值。取过地址（交给别的函数填、按片填的缓冲）、改过一部分（p.x = 1、xs[i] = v）就当赋过了。

走法在 flow.bsl：不好（bad）是还空着，也许有值了是 maybe。循环先照进来时的样子走一圈，转回来的路上有赋过值的，就改成 maybe 再走一遍：
if (i != 0) use(last); last = x; 不说，sum += x; 照说（转回来之前一定先读过它，已经说了）。

离开函数时要做的（defer、errdefer）也算读：defer f.close(); f = try open(); 出错时关的是个乱的。它里面带条件的那些不算
（defer if (opened) f.close();）。
*//
import std.core.fmt;
import .body.{Body};
import .hir;
import .hir.{Expr, Local, Stmt};
import .flow.{Walk};

const W = Walk(Rules);
const Rules = struct {
    pub const length_counts = true;
    pub const parts_count = true;
    pub fn broke(_: *W) void {}
    pub fn asked(_: *W, _: *const hir.IfaceCall) bool { return false; }
    pub fn part_read(_: *W, _: *Local) void {}
    pub fn taken(w: *W, bits: u128) void { w.now.put(bits); }
    pub fn spot(l: *Local) *u8 { return &l.slot; }

    pub fn declared(w: *W, l: *Local, init: ?*Expr) void {
        var one: u128 = 0;
        if (init) |e| {
            const from = if (e.data is .local x) w.bit(x) else 0;
            if (from == 0) return w.read(e);
            one = w.number(l); // const last = got;：抄过来的和原来的一样空着，用它的时候才算读
            w.now.bad &= ~one;
            w.now.maybe &= ~one;
            if (w.now.bad & from != 0) w.now.bad |= one;
            if (w.now.maybe & from != 0) w.now.maybe |= one;
        } else if (l.blank) {
            one = w.number(l);
            w.now.maybe &= ~one;
            w.now.bad |= one;
        }
        w.here |= one;
    }

    pub fn assigned(_: *W, _: *Local, _: *Expr) void {}
    pub fn stored(_: *W, _: *Expr, _: *Expr) void {}
    pub fn entering(_: *W, _: *Stmt) void {}
    pub fn called(_: *W, _: hir.Call) bool { return false; }
    pub fn closing(_: *W, _: usize) void {}
    pub fn written(w: *W, l: *Local) void { w.now.put(w.bit(l)); }

    pub fn seen(w: *W, l: *Local, e: *Expr) void {
        const one = w.bit(l);
        if (w.now.bad & one == 0) return;
        w.now.bad &= ~one;
        if (w.quiet != 0 or w.told & one != 0) return; // 一个变量说一次
        w.told |= one;
        say(w.b, l, e);
    }

    // 离开这一块时才做：动到外面的变量，从这里起就当也许有值了
    pub fn deferred(w: *W, x: hir.ScopeExit) void { w.now.put(w.mentioned_in(x.action) & ~w.here); }

    // return out;：一整个空着的结构体、数组交回去，是让调用的去填的（泛型里字段一个都没轮到的也在里面）
    pub fn skips(e: *const Expr) bool {
        const x = if (e.data is .err_wrap_ok v) v ?? return false else e;
        return x.data == .local and x.ty.data in .{ .struct_, .array };
    }

    // 从这里离开函数：记着的 defer 一条条做
    pub fn leaving(w: *W, at: *const Stmt, failed: bool) void {
        if (w.now.bad == 0 or w.quiet != 0) return;
        for x in w.exits.items {
            if (x.on_error and !failed) continue;
            const e = Rules.used_unset(w, x.action) ?? continue;
            const l = e.data.local;
            w.told |= w.bit(l);
            say_left(w.b, l, e, at);
        }
    }

    // 一定会走到的那部分里，用到的头一个空着的（数组多半是缓冲，不算）
    fn used_unset(w: *W, s: *const Stmt) ?*Expr {
        return switch (s.data) {
            .expr => |e| Rules.unset_in(w, e),
            .block => |b| {
                for x in b.stmts.items { if (Rules.used_unset(w, x)) |e| return e; }
                return null;
            },
            .if_ => |x| Rules.unset_in(w, x.cond),
            .var_ => |v| if (v.init) |e| Rules.unset_in(w, e) else null,
            .assign => |x| Rules.unset_in(w, x.rhs),
            else => null
        };
    }

    fn unset_in(w: *W, e: *Expr) ?*Expr {
        switch (e.data) {
            .local => |l| return if (w.now.bad & ~w.told & w.bit(l) != 0 and l.ty.data != .array) e
                else null,
            .logical => |x| return Rules.unset_in(w, x.lhs),
            .if_expr => |x| return Rules.unset_in(w, x.cond),
            .stmt_expr => |x| {
                for s in x.body.stmts.items { if (Rules.used_unset(w, s)) |r| return r; }
            },
            else => {}
        }
        var found: ?*Expr = null;
        hir.each_child(e, |x| => { if (found == null) found = Rules.unset_in(w, x); });
        return found;
    }
};

fn say(b: *Body, l: *const Local, e: *const Expr) void {
    b.x.c.warn(
        "S131", e.span,
        fmt.alloc_print(
            b.al(),
            $"'{l.name}' is read here, and nothing has been put in it yet: it still holds the garbage of 'undefined'"
        )
    );
    b.x.c.note(l.span, "give it its first value here, or before this line");
}

fn say_left(b: *Body, l: *const Local, e: *const Expr, at: *const Stmt) void {
    b.x.c.warn(
        "S131", e.span,
        fmt.alloc_print(
            b.al(),
            $"this runs when the function leaves, and there's a way out before '{l.name}' has been given a value: it gets the garbage of 'undefined'"
        )
    );
    b.x.c.note(at.span, fmt.alloc_print(b.al(), $"the way out; write the defer after '{l.name}' has its value"));
}

/// 函数体查完、没有错的
pub fn read_unset(b: *Body, body: *hir.Block) void {
    if (b.x.c.w.guessing or !b.locals.items.any(|l| => l.*.blank)) return;
    var w = W{ .b, .rules = .{} };
    w.block(body);
}
