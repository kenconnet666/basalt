//*
照执行的先后走一遍 HIR，给每个变量记着现在是什么样子：没赋值就读（unset.bsl）、放掉以后又用（freed.bsl）共用这套走法，各有各的规矩。

每个变量一位：不好（bad，走到这里的每条路上都……）、也许好（maybe）、碰过（hit，有一条路上……）。两条路合起来：bad 要两边都是（到不了的那边
不算），hit 有一边就算。循环先照进来时的样子走一圈（不报），转回来的路上变了的合进去再走一遍。
*//
import std.core.collections.{RawList};
import .body.{Body};
import .hir;
import .hir.{Expr, Local, Stmt};
import .types;

pub const State = struct {
    bad: u128 = 0, // 走到这里的每条路上都不好（没赋过值、放掉了）
    maybe: u128 = 0, // 有一条路上是好的；两个位都是 0 是说不着（到不了，或者还没轮到它）
    hit: u128 = 0, // 有一条路上碰过（它指着的列表长过）

    pub fn put(self: *State, bits: u128) void { // 好了：不好的不算了（说不着的还是说不着）
        self.maybe |= self.bad & bits;
        self.bad &= ~bits;
        self.hit &= ~bits;
    }
};

pub fn both(a: State, b: State) State {
    const maybe = a.maybe | b.maybe;
    return .{ .bad = (a.bad | b.bad) & ~maybe, .maybe, .hit = a.hit | b.hit };
}

// 正在走的循环（带标签的 switch、只走一遍的分派也是）：break 出去的、转回来的
const Loop = struct { target: *hir.While, left: State = .{}, back: State = .{} };

/// R 是规矩，要有：
/// - spot(l) *u8：变量的号放在哪（两个检查各用各的）；length_counts：只问它多长算不算读；parts_count：读它的一格算不算读它（不算的走 part_read）；
/// - declared(w, l, init)、assigned(w, l, rhs)：l 有了（新的）值；stored(w, lhs, rhs)：往别的地方（字段、元素）放了新的；written(w, l)：改了它的一部分、取了地址；seen(w, l, e)：当值读它；
/// - entering(w, body)：要走一圈循环的体；
/// - taken(w, bits)：交给了看不进去的地方（闭包、汇编、套得太深的循环）；
/// - called(w, c)：一次调用，自己走过实参的给 true；
/// - asked(w, x)：经接口调的，同 called；
/// - broke(w)：刚做的那件事出错了，走进了出错那边（try、catch）；
/// - deferred(w, x)：记下一条 defer；closing(w, from)：走到块尾，第 from 条起的 defer 要做了；leaving(w, at, failed)：从这里离开函数。
pub const Walk(R: type) = struct {
    b: *Body,
    rules: R,
    now: State = .{},
    loops: RawList(Loop) = .{},
    exits: RawList(hir.ScopeExit) = .{}, // 还没做的 defer / errdefer
    count: u32 = 0,
    told: u128 = 0,
    here: u128 = 0, // 正在走的这一块里声明的
    quiet: u32 = 0, // 还在试着走（循环的头一遍）：不报
    depth: u32 = 0, // 套了几层循环

    pub fn bit(_: *const Self, l: *Local) u128 {
        return if (R.spot(l).* == 0) 0 else 1 as u128 << (R.spot(l).* - 1) as u7;
    }

    pub fn block(self: *Self, b: *hir.Block) void {
        const outer = self.here;
        const pending = self.exits.items.len;
        if (!b.flat) self.here = 0;
        for s in b.stmts.items { self.stmt(s); }
        if (b.flat) return;
        R.closing(self, pending);
        self.here = outer;
        self.exits.truncate(pending);
    }

    pub fn stmt(self: *Self, s: *Stmt) void {
        switch (s.data) {
            .expr => |e| {
                if (e.data != .local) self.read(e); // _ = x;
                if (e.ty.data == .noreturn) self.now = .{};
            },
            .var_ => |v| R.declared(self, v.local, v.init),
            .assign => |x| {
                self.read(x.rhs);
                self.write(x.lhs);
                if (x.lhs.data is .local l) R.assigned(self, l, x.rhs) else R.stored(self, x.lhs, x.rhs);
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
                self.empty(x.cond, false);
                self.stmt(x.then);
                const then = self.now;
                self.now = before;
                self.empty(x.cond, true);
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
                if (r.value) |v| if (!R.skips(v)) self.read(v);
                R.leaving(self, s, r.errors == .yes);
                self.now = .{};
            },
            .unreachable_ => self.now = .{},
            .same_len => |x| {
                self.read(x.a);
                self.read(x.b);
            },
            .scope_exit => |x| {
                R.deferred(self, x);
                self.exits.push(self.b.al(), x);
            },
            .err_trace => {}
        }
    }

    // 给它一个号；不用管的（不占地方的类型、多过 128 个）是 0
    pub fn number(self: *Self, l: *Local) u128 {
        const spot = R.spot(l);
        if (spot.* == 0) {
            if (self.count == 128 or types.type_size(&self.b.tt().layout, l.ty) == 0) return 0;
            self.count += 1;
            spot.* = self.count as u8;
        }
        return self.bit(l);
    }

    pub fn loop(self: *Self, w: *hir.While) void {
        // 套得深的不试：里面提到过的都当也许有值
        if (self.depth >= 4) {
            const whole = Stmt{ .span = .{}, .data = .{ .while_ = w } };
            R.taken(self, self.mentioned_in(&whole));
            self.round(w);
            return;
        }
        const before = self.now;
        self.quiet += 1;
        const head = both(before, self.round(w));
        self.quiet -= 1;
        if (self.quiet != 0 and head.bad == before.bad and head.hit == before.hit) return; // 外面那层也在试，转回来又没有添什么：这一遍的就算数
        self.now = head;
        self.round(w);
    }

    // 走一圈；给的是转回来的路上的样子，出了循环的留在 now 里
    @discardable
    pub fn round(self: *Self, w: *hir.While) State {
        self.loops.push(self.b.al(), .{ .target = w });
        self.depth += 1;
        defer self.depth -= 1;
        if (w.cond) |c| self.read(c);
        if (w.body) |x| R.entering(self, x);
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

    pub fn switch_(self: *Self, w: *const hir.Switch) void {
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

    // 条件是 x != null（或者它的反面），走的是哪边：那边的 x 是空的，里面没有东西可说
    fn empty(self: *Self, cond: *Expr, failed: bool) void {
        switch (cond.data) {
            .unary => |u| if (u.op == .not) self.empty(u.operand, !failed),
            .intrinsic => |x| if (x.op in .{ .expect, .unpredictable }
                and x.args.len != 0) self.empty(x.args[0], failed), // try 的判断外面也有一层
            .err_is_err => if (!failed) R.broke(self), // 刚做的那件事没成，走的是出错那边
            .opt_has => |x| if (failed and x.data == .local) { // 算作说不着：合起来时听另一边的
                const l = x.data.local;
                var one = self.bit(l);
                // if (old) |n|，old 是 var：条件里先抄了一份，空的是 old
                if (l.hidden and l.from.items.len == 1) if (l.from.items[0].data is .local own) {
                    one |= self.bit(own);
                };
                self.now.maybe &= ~one;
                self.now.bad &= ~one;
                self.now.hit &= ~one;
            },
            else => {}
        }
    }

    // failed：then 是 cond 不成立才走的（or 的右边）
    pub fn either(self: *Self, cond: *Expr, then: *Expr, otherwise: ?*Expr, failed: bool) void {
        const before = self.now;
        self.empty(cond, failed);
        self.read(then);
        const first = self.now;
        self.now = before;
        self.empty(cond, !failed);
        if (otherwise) |x| self.read(x);
        self.now = both(first, self.now);
    }

    // 当值读
    pub fn read(self: *Self, e: *Expr) void {
        switch (e.data) {
            .local => |l| R.seen(self, l, e),
            .call => |c| if (!R.called(self, c)) hir.each_child(e, |x| => self.read(x)),
            .iface_call => |x| if (!R.asked(self, x)) hir.each_child(e, |y| => self.read(y)),
            .addr_of => |x| self.write(x),
            .field => |x| if (R.parts_count or x.base.data != .local) self.read(x.base)
                else R.part_read(self, x.base.data.local),
            .len => |x| if (x.ty.data != .array and (R.length_counts or x.data != .local)) self.read(x), // 数组多长写在类型里
            .slice => |x| {
                if (x.base.ty.data in .{ .slice, .pointer }) self.read(x.base) else self.write(x.base);
                self.read(x.lo);
                if (x.hi) |h| self.read(h);
            },
            .logical => |x| {
                self.read(x.lhs);
                self.either(x.lhs, x.rhs, null, !x.is_and);
            },
            .if_expr => |x| {
                self.read(x.cond);
                self.either(x.cond, x.then, x.otherwise, false);
            },
            .stmt_expr => |x| {
                self.block(x.body);
                if (x.value) |v| self.read(v);
            },
            .make_closure, .asm => R.taken(self, self.mentioned(e)),
            else => hir.each_child(e, |x| => self.read(x))
        }
        if (e.ty.data == .noreturn) self.now = .{};
    }

    // 放东西进去的地方（整个、一部分），或者取它的地址
    pub fn write(self: *Self, e: *Expr) void {
        switch (e.data) {
            .local => |l| R.written(self, l),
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

    // 一段代码里提到的
    pub fn mentioned_in(self: *Self, s: *const Stmt) u128 {
        var bits: u128 = 0;
        hir.each_part(s, |e| => { bits |= self.mentioned(e); }, |x| => { bits |= self.mentioned_in(x); });
        return bits;
    }

    pub fn mentioned(self: *Self, e: *Expr) u128 {
        if (e.data is .local l) return self.bit(l);
        var bits: u128 = 0;
        if (e.data is .stmt_expr x) for s in x.body.stmts.items { bits |= self.mentioned_in(s); }
        hir.each_child(e, |x| => { bits |= self.mentioned(x); });
        return bits;
    }
};
