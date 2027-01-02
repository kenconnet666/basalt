//*
写进去的没推出去就离开了（S133，2027-01-02 自己定的）：

    var out = f.writer(fs, &room);
    for x in rows { try out.print($"{x}\n"); }
    return;                       // 缓冲里剩的那截没写进文件：一千行少了最后几百字节，编译、运行都不响

带缓冲的（io.BufferedWriter、文件的 writer）最后要 flush，压缩包、表格、XML 这类最后要 finish。写过以后、走到 return 或者它那个块的末尾时还没调的就说。
自己写的类型在那个方法上标 @finishes；标准库里的先按名字认（种子那份编译器不认新属性，换了种子改成标上）。

只说肯定的：
- 只管平常离开的路：try、return error.x 走掉的本来就没写成（write 出错、接着往下走的也一样）；
- 交给别的函数（json.write(out.writer(), x)）、存成变量（const w = out.writer();）再写的也算写过；那个函数里会替它推的（看函数体，跟着交几手），
  说不准，从那里起不说，直到这边又直接写了；
- 没给缓冲的（f.writer(fs)）写一段出去一段，不管；
- 存进别的东西里（.{ .w = &out }）、整个交出去、有 defer 管着、被 lambda 拿着的，以后都不说；
- 测试里的不说。
走法在 flow.bsl：bad 是“写过、还没推”，maybe 是说不准。
*//
import std.core.collections.{RawList};
import std.core.fmt;
import .body.{Body};
import .checker.{Span, World};
import .constants.{ensure_body};
import .flow.{Walk};
import .hir;
import .hir.{Expr, Local, Stmt};
import .lookup.{in_test_code};
import .types.{Type};

const W = Walk(Rules);

const Tie = struct { l: *Local, of: *Local };

const Rules = struct { // flow.Walk 要的那几个
    ties: RawList(Tie) = .{}, // 经它写的算谁的：const w = out.writer();、print 贴进来时的 self
    lost: u128 = 0, // 存到别处去了、defer 管着的：再也说不准

    pub const length_counts = false;
    pub const parts_count = false;
    pub fn part_read(_: *W, _: *Local) void {}
    pub fn spot(l: *Local) *u8 { return &l.unsent; }
    pub fn skips(_: *const Expr) bool { return false; }
    pub fn entering(_: *W, _: *Stmt) void {}
    pub fn stored(_: *W, _: *Expr, _: *Expr) void {}

    pub fn taken(w: *W, bits: u128) void {
        w.rules.lost |= bits;
        w.now.bad &= ~bits;
    }

    pub fn declared(w: *W, l: *Local, init: ?*Expr) void {
        const e = init ?? return;
        if (root(w, e)) |of| { w.rules.ties.push(w.b.al(), .{ .l, .of }); return; }
        w.read(e);
        if (l.hidden or finisher(l.ty).len == 0 or unbuffered(e)) return;
        const one = w.number(l);
        w.rules.lost &= ~one;
        w.now.bad &= ~one;
        w.now.maybe &= ~one;
        w.here |= one;
    }

    pub fn assigned(w: *W, l: *Local, _: *Expr) void { taken(w, w.bit(l)); }
    pub fn written(w: *W, l: *Local) void { taken(w, w.bit(l)); } // 地址存到别处去了
    pub fn seen(w: *W, l: *Local, _: *Expr) void { taken(w, w.bit(tied(w, l) ?? l)); }

    pub fn called(w: *W, c: hir.Call) bool {
        for x, i in c.args, [0..) {
            const l = root(w, x) ?? { w.read(x); continue; };
            const own = i == 0 and c.callee.owner != null and c.callee.owner == l.ty;
            if (own and c.callee.decl.name == "writer") { taken(w, w.bit(l)); continue; } // 当实参、另起名字的上面认过了：走到这里是存到别处去了
            if (own and c.callee.decl.name == finisher(l.ty)) done(w, l)
            else if (own or !pushes(w.b.x.c.w, c.callee, i, 4)) wrote(w, l)
            else unsure(w, l);
        }
        return true;
    }

    // 经 io.Writer 调的：w.write(…)、w.flush()
    pub fn asked(w: *W, x: *const hir.IfaceCall) bool {
        const l = root(w, x.iface) ?? return false;
        for a in x.args { w.read(a); }
        if (slot_name(x) in .{ "flush", "finish" }) done(w, l) else wrote(w, l);
        return true;
    }

    // 没写成的那条路：剩在缓冲里的不算丢。贴进来的函数里 try 走掉的，和写成、推完的后面汇到一起
    pub fn broke(w: *W) void { w.now.bad = 0; }

    pub fn deferred(w: *W, x: hir.ScopeExit) void { if (!x.on_error) taken(w, w.mentioned_in(x.action)); }

    pub fn closing(w: *W, _: usize) void {
        const left = w.now.bad & w.here;
        if (left != 0) tell(w, left, null);
        w.now.bad &= ~w.here;
        w.now.maybe &= ~w.here;
    }

    pub fn leaving(w: *W, at: *const Stmt, failed: bool) void {
        if (!failed and w.now.bad != 0) tell(w, w.now.bad, at);
    }
};

fn wrote(w: *W, l: *Local) void {
    const one = w.bit(l) & ~w.rules.lost;
    w.now.bad |= one;
    w.now.maybe &= ~one;
}

fn done(w: *W, l: *Local) void {
    const one = w.bit(l);
    w.now.bad &= ~one;
    w.now.maybe &= ~one;
}

fn unsure(w: *W, l: *Local) void {
    const one = w.bit(l);
    w.now.bad &= ~one;
    w.now.maybe |= one;
}

fn tell(w: *W, bits: u128, at: ?*const Stmt) void {
    if (w.quiet != 0) return;
    const b = w.b;
    const c = b.x.c;
    for l in b.locals.items {
        const one = w.bit(l);
        if (bits & ~w.told & one == 0) continue;
        w.told |= one;
        const m = finisher(l.ty);
        const kept = if (m == "flush") "the last part of what's written into it is still in its buffer, and is lost"
            else "what it has written isn't complete";
        const where = if (at != null) "when this returns" else "at the end of its block";
        c.warn("S133", if (at) |s| s.span else l.span, fmt.alloc_print(
            b.al(),
            $"'{l.name}' isn't {if (m == "flush") "flushed" else "finished"} {where}: {kept}; write 'try {l.name}.{m}();' before that"
        ));
        const s = at ?? continue;
        c.note(l.span, fmt.alloc_print(b.al(), $"'{l.name}' is made here"));
        const f = b.func ?? continue;
        if ((f.ty ?? continue).data.function.ret.data != .error_union) continue;
        const indent = indent_at(c.w, s.span);
        const pad = if (c.span_text(s.span).starts_with("}")) "    " else ""; // 走到函数末尾：插在右花括号前面
        c.guess(
            fmt.alloc_print(b.al(), $"write 'try {l.name}.{m}();' before it"), .{ ..s.span, .end = s.span.begin },
            fmt.alloc_print(b.al(), $"{pad}try {l.name}.{m}();\n{indent}")
        );
    }
}

fn indent_at(w: *World, at: Span) []const u8 {
    const text = w.prog.units.items[at.unit].text;
    const from = if (text[0..at.begin].last_index_of("\n")) |k| k + 1 else 0;
    const line = text[from..at.begin];
    return line[0 .. line.len - line.trim_start(" \t").len];
}

// f.writer(fs)：没给缓冲（空的），写一段出去一段，没有要推的
fn unbuffered(e: *const Expr) bool {
    return switch (e.data) {
        .call => |c| c.args.any(|x| => x.ty.data is .slice s and !s.is_const and is_constant(x)),
        .cast => |c| unbuffered(c.value),
        else => false,
    };
}

// 用完以前要调的那个方法；没有是空的
fn finisher(t: *Type) []const u8 {
    const nd = t.named() ?? return "";
    for name in .{ "flush", "finish" } {
        const m = nd.methods.get(name) ?? continue;
        for a in m.decl.attrs { if (a.name == "finishes") return name; }
    }
    // 标准库的：等种子认得 @finishes 再标上
    const ours = nd.name.ends_with(".BufferedWriter") or nd.name.ends_with(".FileWriter"); // 名字带着模块
    if (ours and nd.name.starts_with("std.") and nd.methods.contains("flush")) return "flush";
    return "";
}

fn tied(w: *const W, l: *const Local) ?*Local {
    for *t in w.rules.ties.items { if (t.l == l) return t.of; }
    return null;
}

// e 是（指着）哪个正看着的：out、&out、out.writer()、print 贴进来的 self
fn root(w: *const W, e: *const Expr) ?*Local {
    return switch (e.data) {
        .addr_of => |x| if (x.data is .local l and l.unsent != 0) l else if (x.data is .deref y) root(w, y) else null,
        .local => |l| tied(w, l),
        .deref => |x| root(w, x),
        .cast => |c| root(w, c.value),
        .make_iface => |m| root(w, m.ptr),
        .call => |c| if (c.callee.decl.name == "writer" and c.args.len == 1) root(w, c.args[0]) else null,
        else => null,
    };
}

fn slot_name(x: *const hir.IfaceCall) []const u8 {
    const t = if (x.iface.ty.data is .pointer p) p.elem else x.iface.ty;
    return if (t.data is .interface_ i) i.methods.items[x.slot as usize].name else "";
}

// 收到的第 k 个参数（一个 Writer、一个指着它的），f 会不会替它推出去、收尾，或者存起来以后再推：说不准的都算会
fn pushes(w: *World, f: *hir.Function, k: usize, deep: u32) bool {
    if (k >= f.params.len or f.is_extern) return true;
    const p = f.params[k];
    if (p.pushes != 0) return p.pushes == 2;
    if (deep == 0 or !ensure_body(w, f)) return true;
    p.pushes = 1; // 绕回自己的先当不会
    var look = Look{ .w, .deep };
    defer look.names.deinit(w.a);
    look.names.push(w.a, p);
    for s in f.body.!.stmts.items { look.stmt(s); }
    p.pushes = if (look.found) 2 else 1;
    return look.found;
}

// 走一遍函数体，看那个参数（连同另起的名字）去哪了
const Look = struct {
    w: *World,
    deep: u32,
    names: RawList(*const Local) = .{},
    found: bool = false,

    // e 就是它：p、&p、p.*、p as io.Writer、p.writer()
    fn is(self: *const Self, e: *const Expr) bool {
        return switch (e.data) {
            .local => |l| self.names.items.any(|x| => x == l),
            .addr_of, .deref => |x| self.is(x),
            .cast => |c| self.is(c.value),
            .make_iface => |m| self.is(m.ptr),
            .call => |c| c.callee.decl.name == "writer" and c.args.len == 1 and self.is(c.args[0]),
            else => false,
        };
    }

    fn stmt(self: *Self, s: *const Stmt) void {
        switch (s.data) {
            .var_ => |v| if (v.init) |e| if (self.is(e)) { self.names.push(self.w.a, v.local); return; },
            .assign => |x| if (self.is(x.rhs)) { self.found = true; },
            .return_ => |r| if (r.value) |e| if (self.is(e)) { self.found = true; },
            else => {},
        }
        if (self.found) return;
        hir.each_part(s, |e| => self.expr(e), |x| => self.stmt(x));
    }

    fn expr(self: *Self, e: *Expr) void {
        if (self.found) return;
        switch (e.data) {
            .iface_call => |x| if (self.is(x.iface)) {
                if (slot_name(x) in .{ "flush", "finish" }) { self.found = true; return; }
                for a in x.args { self.expr(a); }
                return;
            },
            .call => |c| {
                for a, i in c.args, [0..) {
                    if (!self.is(a)) { self.expr(a); continue; }
                    if (c.callee.decl.name in .{ "flush", "finish" } or pushes(self.w, c.callee, i, self.deep - 1))
                        self.found = true;
                }
                return;
            },
            .struct_init, .array_init => |xs| if (xs.any(|x| => self.is(x))) { self.found = true; return; }, // 存起来了
            .union_init => |u| if (u.payload) |x| if (self.is(x)) { self.found = true; return; },
            .make_closure => |m| if (m.func.captured.any(|l| => self.names.items.any(|x| => x == l))) {
                self.found = true;
                return;
            },
            .stmt_expr => |x| { for s in x.body.stmts.items { self.stmt(s); } },
            else => {},
        }
        hir.each_child(e, |x| => self.expr(x));
    }
};

/// 函数体查完、没有错的
pub fn on_the_way_out(b: *Body, body: *hir.Block) void {
    if (b.x.c.w.guessing) return;
    if (!b.locals.items.any(|l| => !l.hidden
        and !l.is_param
        and finisher(l.ty).len != 0
        and !in_test_code(b.x.c, l.span)))
        return;
    var w = W{ .b, .rules = .{} };
    defer w.rules.ties.deinit(b.al());
    w.block(body);
}
