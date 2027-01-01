//*
没赋过值就读（S131）：

    var best: f32 = undefined;
    for x in xs { best = #max(best, x); }      // 头一圈读到的是乱的

debug 档填的是 0xAA，release 档是栈上剩的东西：有时候碰巧是 0，换一处编就不对了。只说肯定的：走到这一句的每条路上都还
没赋过值。取过地址（交给别的函数填、按片填的缓冲）、改过一部分（p.x = 1、xs[i] = v）就当赋过了。

做法是照执行的先后走一遍 HIR，每个这样的变量三种状态：空着（unset）、也许有值了（maybe）、说不着（到不了这里、或者刚
报过；两个位都是 0）。两条路合起来：有一条是 maybe 就是 maybe，说不着的听另一条的。循环先照进来时的样子走一遍，转回来的
路上有赋过值的，就改成 maybe 再走一遍：if (i != 0) use(last); last = x; 不说，sum += x; 照说（转回来之前一定先读过它）。

离开函数时要做的（defer、errdefer）也算读：defer f.close(); f = try open(); 出错时关的是个乱的。它里面带条件的那些不算
（defer if (opened) f.close();）。
*//
import std.core.collections.{RawList};
import std.core.fmt;
import .body.{Body};
import .hir;
import .hir.{Expr, Local, Stmt};
import .types;

const State = struct {
    unset: u128 = 0,
    maybe: u128 = 0,

    fn put(self: *State, bits: u128) void { // 赋了值：空着的不空了（说不着的还是说不着）
        self.maybe |= self.unset & bits;
        self.unset &= ~bits;
    }
};

fn both(a: State, b: State) State {
    const maybe = a.maybe | b.maybe;
    return .{ .unset = (a.unset | b.unset) & ~maybe, .maybe };
}

// 正在走的循环（带标签的 switch、只走一遍的分派也是）：break 出去的、转回来的
const Loop = struct { target: *hir.While, left: State = .{}, back: State = .{} };

const Walk = struct {
    b: *Body,
    now: State = .{},
    loops: RawList(Loop) = .{},
    exits: RawList(hir.ScopeExit) = .{}, // 还没做的 defer / errdefer
    count: u32 = 0,
    told: u128 = 0,
    here: u128 = 0, // 正在走的这一块里声明的
    quiet: u32 = 0, // 还在试着走（循环的头一遍）：不报
    depth: u32 = 0, // 套了几层循环

    fn bit(_: *const Walk, l: *const Local) u128 { return if (l.slot == 0) 0 else 1 as u128 << (l.slot - 1) as u7; }

    fn block(self: *Walk, b: *hir.Block) void {
        const outer = self.here;
        const pending = self.exits.items.len;
        if (!b.flat) self.here = 0;
        for s in b.stmts.items { self.stmt(s); }
        if (b.flat) return;
        self.here = outer;
        self.exits.truncate(pending);
    }

    fn stmt(self: *Walk, s: *Stmt) void {
        switch (s.data) {
            .expr => |e| {
                if (e.data != .local) self.read(e); // _ = x;
                if (e.ty.data == .noreturn) self.now = .{};
            },
            .var_ => |v| self.declare(v.local, v.init),
            .assign => |x| {
                self.read(x.rhs);
                self.write(x.lhs);
            },
            .compound_assign => |x| {
                self.read(x.rhs);
                self.read(x.lhs);
                self.write(x.lhs);
            },
            .block => |b| self.block(b),
            .if_ => |x| {
                self.read(x.cond);
                const before = self.now;
                self.stmt(x.then);
                const then = self.now;
                self.now = before;
                if (x.otherwise) |o| self.stmt(o);
                self.now = both(then, self.now);
            },
            .while_ => |w| self.loop(w),
            .switch_ => |*w| self.switch_(w),
            .break_ => |x| {
                for *l in self.loops.items { if (l.target == x.target) l.left = both(l.left, self.now); }
                self.now = .{};
            },
            .continue_ => |x| {
                for *l in self.loops.items { if (l.target == x.target) l.back = both(l.back, self.now); }
                self.now = .{};
            },
            .return_ => |r| {
                if (r.value) |v| if (!is_shell(v)) self.read(v);
                self.leave(s, r.errors == .yes);
                self.now = .{};
            },
            .unreachable_ => self.now = .{},
            .same_len => |x| {
                self.read(x.a);
                self.read(x.b);
            },
            // 离开这一块时才做：动到外面的变量，从这里起就当也许有值了
            .scope_exit => |x| {
                self.now.put(self.mentioned_in(x.action) & ~self.here);
                self.exits.push(self.b.al(), x);
            },
            .err_trace => {}
        }
    }

    fn declare(self: *Walk, l: *Local, init: ?*Expr) void {
        var one: u128 = 0;
        if (init) |e| {
            const from = if (e.data is .local x) self.bit(x) else 0;
            if (from == 0) return self.read(e);
            one = self.number(l); // const last = got;：抄过来的和原来的一样空着，用它的时候才算读
            self.now.unset &= ~one;
            self.now.maybe &= ~one;
            if (self.now.unset & from != 0) self.now.unset |= one;
            if (self.now.maybe & from != 0) self.now.maybe |= one;
        } else if (l.blank) {
            one = self.number(l);
            self.now.maybe &= ~one;
            self.now.unset |= one;
        }
        self.here |= one;
    }

    // 给它一个号；不用管的（不占地方的类型、多过 128 个）是 0
    fn number(self: *Walk, l: *Local) u128 {
        if (l.slot == 0) {
            if (self.count == 128 or types.type_size(&self.b.tt().layout, l.ty) == 0) return 0;
            self.count += 1;
            l.slot = self.count as u8;
        }
        return self.bit(l);
    }

    fn loop(self: *Walk, w: *hir.While) void {
        // 套得深的不试：里面提到过的都当也许有值
        if (self.depth >= 4) {
            const whole = Stmt{ .span = .{}, .data = .{ .while_ = w } };
            self.now.put(self.mentioned_in(&whole));
            self.round(w);
            return;
        }
        const before = self.now;
        self.quiet += 1;
        const head = both(before, self.round(w));
        self.quiet -= 1;
        if (self.quiet != 0 and head.unset == before.unset) return; // 外面那层也在试，转回来又没有添什么：这一遍的就算数
        self.now = head;
        self.round(w);
    }

    // 走一圈；给的是转回来的路上的样子，出了循环的留在 now 里
    @discardable
    fn round(self: *Walk, w: *hir.While) State {
        self.loops.push(self.b.al(), .{ .target = w });
        self.depth += 1;
        defer self.depth -= 1;
        if (w.cond) |c| self.read(c);
        const out = if (w.cond != null or w.once) self.now else State{};
        if (w.body) |x| self.stmt(x);
        const end = self.now;
        const l = self.loops.pop().!;
        self.now = if (w.once) State{} else both(end, l.back);
        if (w.cont) |x| self.stmt(x);
        const back = if (w.once) l.back else self.now;
        self.now = both(if (w.once) end else out, l.left);
        return back;
    }

    fn switch_(self: *Walk, w: *const hir.Switch) void {
        self.read(w.subject);
        const before = self.now;
        var after = State{};
        if (w.otherwise) |o| {
            self.stmt(o);
            after = self.now;
        }
        for c in w.cases {
            self.now = before;
            if (c.body) |x| self.stmt(x);
            after = both(after, self.now);
        }
        self.now = after;
    }

    fn either(self: *Walk, then: *Expr, otherwise: ?*Expr) void {
        const before = self.now;
        self.read(then);
        const first = self.now;
        self.now = before;
        if (otherwise) |x| self.read(x);
        self.now = both(first, self.now);
    }

    // 当值读
    fn read(self: *Walk, e: *Expr) void {
        switch (e.data) {
            .local => |l| {
                const one = self.bit(l);
                if (self.now.unset & one == 0) return;
                self.now.unset &= ~one;
                if (self.quiet != 0 or self.told & one != 0) return; // 一个变量说一次
                self.told |= one;
                say(self.b, l, e);
            },
            .addr_of => |x| self.write(x),
            .len => |x| if (x.ty.data != .array) self.read(x), // 数组多长写在类型里
            .slice => |x| {
                if (x.base.ty.data in .{ .slice, .pointer }) self.read(x.base) else self.write(x.base);
                self.read(x.lo);
                if (x.hi) |h| self.read(h);
            },
            .logical => |x| {
                self.read(x.lhs);
                self.either(x.rhs, null);
            },
            .if_expr => |x| {
                self.read(x.cond);
                self.either(x.then, x.otherwise);
            },
            .stmt_expr => |x| {
                self.block(x.body);
                if (x.value) |v| self.read(v);
            },
            .make_closure, .asm => self.now.put(self.mentioned(e)),
            else => hir.each_child(e, |x| => self.read(x))
        }
        if (e.ty.data == .noreturn) self.now = .{};
    }

    // 放东西进去的地方（整个、一部分），或者取它的地址
    fn write(self: *Walk, e: *Expr) void {
        switch (e.data) {
            .local => |l| self.now.put(self.bit(l)),
            .field => |x| self.write(x.base),
            .index => |x| {
                self.read(x.index);
                if (x.base.ty.data in .{ .slice, .pointer }) self.read(x.base) else self.write(x.base); // 数组、向量的一格
            },
            .payload => |x| self.write(x.base),
            .opt_value => |x| self.write(x.opt),
            .err_value => |x| self.write(x),
            else => self.read(e)
        }
    }

    // 从这里离开函数：记着的 defer 一条条做
    fn leave(self: *Walk, at: *const Stmt, failed: bool) void {
        if (self.now.unset == 0 or self.quiet != 0) return;
        for x in self.exits.items {
            if (x.on_error and !failed) continue;
            const e = self.used_unset(x.action) ?? continue;
            const l = e.data.local;
            self.told |= self.bit(l);
            say_left(self.b, l, e, at);
        }
    }

    // 一定会走到的那部分里，用到的头一个空着的（数组多半是缓冲，不算）
    fn used_unset(self: *Walk, s: *const Stmt) ?*Expr {
        return switch (s.data) {
            .expr => |e| self.unset_in(e),
            .block => |b| {
                for x in b.stmts.items { if (self.used_unset(x)) |e| return e; }
                return null;
            },
            .if_ => |x| self.unset_in(x.cond),
            .var_ => |v| if (v.init) |e| self.unset_in(e) else null,
            .assign => |x| self.unset_in(x.rhs),
            else => null
        };
    }

    fn unset_in(self: *Walk, e: *Expr) ?*Expr {
        switch (e.data) {
            .local => |l| return if (self.now.unset & ~self.told & self.bit(l) != 0 and l.ty.data != .array) e
                else null,
            .logical => |x| return self.unset_in(x.lhs),
            .if_expr => |x| return self.unset_in(x.cond),
            .stmt_expr => |x| {
                for s in x.body.stmts.items { if (self.used_unset(s)) |r| return r; }
            },
            else => {}
        }
        var found: ?*Expr = null;
        hir.each_child(e, |x| => { if (found == null) found = self.unset_in(x); });
        return found;
    }

    // 一段代码里提到的
    fn mentioned_in(self: *Walk, s: *const Stmt) u128 {
        var bits: u128 = 0;
        hir.each_part(s, |e| => { bits |= self.mentioned(e); }, |x| => { bits |= self.mentioned_in(x); });
        return bits;
    }

    fn mentioned(self: *Walk, e: *Expr) u128 {
        if (e.data is .local l) return self.bit(l);
        var bits: u128 = 0;
        if (e.data is .stmt_expr x) for s in x.body.stmts.items { bits |= self.mentioned_in(s); }
        hir.each_child(e, |x| => { bits |= self.mentioned(x); });
        return bits;
    }
};

// return out;：一整个空着的结构体、数组交回去，是让调用的去填的（泛型里字段一个都没轮到的也在里面）
fn is_shell(e: *const Expr) bool {
    const x = if (e.data is .err_wrap_ok v) v ?? return false else e;
    return x.data == .local and x.ty.data in .{ .struct_, .array };
}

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
    var w = Walk{ .b };
    w.block(body);
}
