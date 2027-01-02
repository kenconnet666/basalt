//*
离开函数时还有东西没放（S110，2027-01-02 自己定的；以前中间的 return 跳过 deinit 那条照写法在语法树上扫，归到这里）：

    var xs = List(u32).init(a);
    while (!in.ended()) xs.push(try read(in)); // 读到一半出错就回去了，已经放进去的没人放
    return xs;

    const f = try fs.open(path, .{});
    if (try f.len(fs) == 0) return 0; // 没关
    …
    f.close(fs);

平时那条路交给了调用的人、或者放掉了，看着什么都没忘；另一条路没什么人走，漏了也不响。头一种少的是声明后面一句 errdefer xs.deinit();，
后一种是把那句写成 defer f.close(fs); 放到声明后面。管的是 return、try、return error.x、catch |e| return e。从头到尾没放过、没交出去的是 S106。

只说肯定的：
- 有一条路走到那一处时它手里有东西、还归这里放，也没有 defer / errdefer 管着。整个交出去（放进别的结构体、传给函数、返回）、
  里面的东西交出去（return xs.items、self.rows = xs.items）、放掉（deinit、to_owned_slice、标了 @releases 的）以后就不归这里了；
- 空的（List(T).init(a)、.{}）手里没有东西，第一次改它以后才算；那一次自己没做成的不算；
- 由几块拼起来的（Conn{ .rec, .plain }、造它时用了有人管着的）不说：那几块常常各有各的 errdefer，再补一句会放两次；
- 拿一个区的分配器造的不用放（照 S106 的认法）。分配器是参数收来的，函数里看不出是哪种：自己在别的路上放过它、有人真拿一份份放的
  （mem.c_allocator()、testing.allocator()）调它才说，后一种附注里指着是哪一处给的（经几手参数传进来也跟得到）；存在字段里的、
  自己写的分配器看不出来，不说；
- 测试里失败本来就是失败，不说。
走法在 flow.bsl：bad 是“手里有、归这里放”，maybe 是交出去了。
*//
import std.core.fmt;
import std.core.collections.{RawList};
import .body.{Body, ReleaseFix, idle_release, release_after, move_release};
import .reach.{carries_address};
import .statements.{release_name};
import .checker.{Span, World};
import .flow.{Walk};
import .hir;
import .lookup.{in_test_code};
import .hir.{Expr, Local, Stmt};
import .regions;
import .calls.{mem_allocator};
import .constants.{ensure_body};

const W = Walk(Rules);

const Rules = struct { // flow.Walk 要的那几个
    calling: bool = false, // 正在算一次调用的实参
    wrote: u128 = 0, // 那次调用头一回往里放东西的
    fresh: u128 = 0, // 刚做完的那次调用会失败，这几个是它头一回放的：它没做成就算还没有

    pub const length_counts = false;
    pub const parts_count = false; // xs.items、d.name：看它里面的，不是把它交出去
    pub fn broke(_: *W) void {}
    pub fn asked(_: *W, _: *const hir.IfaceCall) bool { return false; }
    pub fn part_read(w: *W, l: *Local) void { // f.handle：拿出系统的句柄自己管了（CloseHandle(f.handle)）
        if (release_name(l.ty) == "close") taken(w, w.bit(l));
    }
    pub fn spot(l: *Local) *u8 { return &l.held; }
    pub fn taken(w: *W, bits: u128) void { w.now.maybe |= bits; w.now.bad &= ~bits; }

    pub fn declared(w: *W, l: *Local, init: ?*Expr) void {
        if (init) |e| {
            w.read(e);
            if (!l.hidden) hand_parts(w, e); // const rows = xs.items;：之后交出去的是它
        }
        if (!mine(w.b, l)) return;
        const how = made(w, init ?? return);
        if (how == .pieces) return;
        const one = w.number(l);
        w.now.maybe &= ~one;
        if (how == .empty) w.now.bad &= ~one else w.now.bad |= one;
        w.here |= one;
    }

    pub fn assigned(w: *W, l: *Local, rhs: *Expr) void { // 换成了别的：说不准了
        taken(w, w.bit(l));
        hand_parts(w, rhs);
    }
    pub fn stored(w: *W, _: *Expr, rhs: *Expr) void { hand_parts(w, rhs); }
    pub fn entering(_: *W, _: *Stmt) void {}
    pub fn seen(w: *W, l: *Local, _: *Expr) void { taken(w, w.bit(l)); } // 整个当值用：交出去了
    pub fn skips(_: *const Expr) bool { return false; }

    pub fn written(w: *W, l: *Local) void { // 改它、把它的地址给出去：从这里起手里有东西了
        const one = w.bit(l) & ~w.now.maybe & ~w.now.bad;
        if (w.rules.calling) w.rules.wrote |= one else w.now.bad |= one;
    }

    pub fn called(w: *W, c: hir.Call) bool {
        const releases = c.callee.releases
            or c.callee.owner != null and c.callee.decl.name in .{ "deinit", "to_owned_slice" };
        const outer = w.rules;
        w.rules = .{ .calling = true };
        for x, i in c.args, [0..) {
            const asks = i == 0 and x.data == .local and c.callee.owner != null and x.ty == c.callee.owner; // f.read(fs, &b)：按值收 self 的方法
            if (!asks and !only_looks(x)) w.read(x);
            if (c.callee.keeps) hand_parts(w, x); // out.push(row.items)
            if (releases) taken(w, w.mentioned(x));
        }
        const wrote = w.rules.wrote & ~w.now.maybe; // 实参都算好了才轮到它往里放：xs.push(try read()) 读不成时还没放
        w.rules = outer;
        w.now.bad |= wrote;
        w.rules.fresh = if (c.callee.ty) |t| (if (t.data.function.ret.data == .error_union) wrote else 0) else 0;
        return true;
    }

    // defer、errdefer 里提到它：从这里起有人管了
    pub fn deferred(w: *W, x: hir.ScopeExit) void { taken(w, w.mentioned_in(x.action)); }

    pub fn closing(w: *W, _: usize) void { // 出了它的块：没交出去的是 S106 的事
        w.now.maybe &= ~w.here;
        w.now.bad &= ~w.here;
    }

    pub fn leaving(w: *W, at: *const Stmt, failed: bool) void {
        if (w.quiet != 0) return;
        if (at.data is .return_ r) if (r.value) |v| hand_parts(w, v); // return .{ .rows = xs.items };
        const left = w.now.bad & ~w.told & ~(if (failed) w.rules.fresh else 0);
        if (left == 0) return;
        for l in w.b.owned.items {
            const one = w.bit(l);
            if (left & one == 0) continue;
            w.told |= one;
            if (!idle_release(w.b.x.c.w, l.ty)) tell(w.b, l, at, failed);
        }
    }
};

// e 里有它拿着的那一段（xs.items、&xs.items[i]、d.name）：交给别处了，归不归这里放说不准
fn hand_parts(w: *W, e: *Expr) void {
    switch (e.data) {
        .field => |f| {
            if (!carries_address(e.ty)) return;
            var base = f.base;
            while (base.data is .field x) base = x.base;
            if (base.data is .local l) Rules.taken(w, w.bit(l));
        },
        .index => |x| if (x.base.ty.data != .array) {} else hand_parts(w, x.base), // xs.items[i]：里面的一个，不是那一段
        .slice => |x| hand_parts(w, x.base),
        .addr_of => |x| if (x.data is .index i) hand_parts(w, i.base) else hand_parts(w, x),
        .cast => |c| hand_parts(w, c.value),
        .opt_wrap, .deref => |x| hand_parts(w, x),
        .err_wrap_ok => |x| if (x) |v| hand_parts(w, v),
        .struct_init, .array_init => |xs| { for x in xs { hand_parts(w, x); } },
        .union_init => |u| if (u.payload) |p| hand_parts(w, p),
        .stmt_expr => |x| if (x.value) |v| hand_parts(w, v),
        .if_expr => |x| {
            hand_parts(w, x.then);
            hand_parts(w, x.otherwise);
        },
        else => {}
    }
}

// 归这个函数放的：新造的、别处放过或者交出去了（从头到尾没放过的由 S106 说）、不是一个区的
fn mine(b: *Body, l: *const Local) bool {
    if (in_test_code(b.x.c, l.span)) return false; // 测试块、test fn、test const 的方法，连同写在里面的 lambda
    return l.released
        and !l.released_inside
        and !l.hidden
        and !l.is_param
        and b.owned.items.any(|x| => x == l)
        and !regions.in_region(b, l);
}

// 造它时用了有人管着的东西（const file = open(); errdefer file.close(); … wrap(file)）：它是不是也要放，看不出来
fn guarded(w: *W, e: *Expr) bool {
    if (e.data is .local l) {
        return w.b.owned.items.any(|x| => x == l) or w.exits.items.any(|x| => mentions(x.action, l));
    }
    var found = false;
    hir.each_child(e, |x| => { found = found or guarded(w, x); });
    return found;
}

fn mentions(s: *const Stmt, l: *const Local) bool {
    var found = false;
    hir.each_part(s, |e| => { found = found or named(e, l); }, |x| => { found = found or mentions(x, l); });
    return found;
}

fn named(e: *Expr, l: *const Local) bool {
    if (e.data is .local x) return x == l;
    var found = e.data is .stmt_expr x and x.body.stmts.items.any(|s| => mentions(s, l));
    hir.each_child(e, |x| => { found = found or named(x, l); });
    return found;
}

// &xs 给的是 *const：只看看
fn only_looks(e: *const Expr) bool {
    return e.data is .addr_of x and x.data == .local and e.ty.data is .pointer p and p.is_const;
}

const Made = enum { empty, full, pieces };

// 这个初值手里有没有东西：空的、一次调用新造的、由几块拼起来的
fn made(w: *W, e: *Expr) Made {
    if (release_name(e.ty) == "close") return .full; // 新开的文件、连接
    return switch (e.data) {
        .cast => |c| made(w, c.value),
        .stmt_expr => |x| { // try f(…)、f(…) catch …：先存进一个隐藏的变量
            if (x.body.stmts.items.len == 0) return .pieces;
            return if (x.body.stmts.items[0].data is .var_ v and v.init != null) made(w, v.init) else .pieces;
        },
        .call => |c| {
            if (regions.only_memory(w.b.x.c.w, e.ty) and makes_bare(w, c.callee)) return .empty; // 自己的资源里有什么看不出来
            return if (c.args.any(|x| => guarded(w, x))) .pieces else .full;
        },
        else => if (bare(w, e)) .empty else .pieces,
    };
}

// 体只有一句 return，给回来的没有要放的：fn init(a: mem.Allocator) Self { return .{ .a }; }
fn makes_bare(w: *W, f: *hir.Function) bool {
    if (!ensure_body(w.b.x.c.w, f)) return false;
    const body = f.body.!.stmts.items;
    return body.len == 1 and body[0].data is .return_ r and (if (r.value) |v| bare(w, v) else false);
}

// 里面没有要放的：常量、分配器、只由这些拼起来的
fn bare(w: *W, e: *Expr) bool {
    return switch (e.data) {
        .struct_init => |xs| xs.all(|x| => bare(w, x)),
        .cast => |c| bare(w, c.value),
        .call => |c| c.args.all(|x| => bare(w, x)) and made(w, e) == .empty,
        .local => e.ty == mem_allocator(w.b.x.c.w) or e.ty.data in .{ .int, .bool_, .float, .enum_ },
        .array_init => |xs| xs.all(|x| => bare(w, x)),
        .union_init => |u| if (u.payload) |p| bare(w, p) else true,
        .opt_wrap, .addr_of, .const_slice => |x| bare(w, x),
        .int, .float, .bool_, .str, .undef, .opt_none, .error_const, .fn_ref, .size_of => true,
        else => false,
    };
}

/// 函数体查完、没有错的
pub fn on_the_way_out(b: *Body, body: *hir.Block) void {
    if (b.x.c.w.guessing or b.owned.items.len == 0) return;
    if (!b.owned.items.any(|l| => mine(b, l))) return;
    var w = W{ .b, .rules = .{} };
    w.block(body);
}

/// 一处漏放：param 是造它时拿的那个分配器参数（不用看它的是 null）
pub const Spill = struct {
    func: *hir.Function,
    param: ?*const Local = null,
    at: Span, // 从哪走掉的
    name: []const u8,
    made: Span,
    text: []const u8,
    fix: ?ReleaseFix,
};

fn tell(b: *Body, l: *const Local, at: *const Stmt, failed: bool) void {
    const w = b.x.c.w;
    const name = release_name(l.ty);
    const open = name == "close";
    const by_hand = if (l.dropped) |x| (if (l.copied) "" else b.x.c.span_text(b.at(x))) else ""; // 成功时交出去的不能写 defer
    const sure = open or l.fed_plain or l.dropped != null or !regions.only_memory(w, l.ty);
    if (!sure and l.fed_param == null) return; // 字段里的、自己写的分配器：看不出来
    const when = if (failed) "when this fails" else "on this way out";
    const state = if (open) "left open" else "left behind";
    const text = if (by_hand.len != 0) fmt.alloc_print(
        w.a,
        $"{when}, '{l.name}' is {state}: '{by_hand}' isn't reached; write 'defer {by_hand};' right after the declaration{if (open) " (if it has to close before the end, give that part a function of its own)" else ""}"
    )
        else if (failed) fmt.alloc_print(
            w.a,
            $"{when}, '{l.name}' is {state}: it's {if (open) "opened" else "made"} above, and on this way out nothing {if (open) "closes" else "releases"} it; write 'errdefer {l.name}.{name}(…);' right after it"
        )
        else fmt.alloc_print(w.a, $"{when}, '{l.name}' is {state}: call '{l.name}.{name}(…)' before this 'return'");
    const s = Spill{
        .func = b.func.!,
        .param = if (sure) null else l.fed_param,
        .at = at.span,
        .name = l.name,
        .made = l.span,
        .text,
        .fix = if (by_hand.len != 0) move_release(b, l) else if (failed) release_after(b, l, "errdefer") else null
    };
    if (sure) say(w, &s, null) else w.spills.push(w.a, s);
}

fn say(w: *World, s: *const Spill, given: ?hir.Given) void {
    const c = &w.mods[s.at.unit];
    c.warn("S110", s.at, s.text);
    if (s.fix) |x| c.guess_all(x.title, x.edits);
    c.note(s.made, fmt.alloc_print(w.a, $"'{s.name}' is made here"));
    if (given) |g| c.note(g.at, fmt.alloc_print(
        w.a,
        $"its memory comes from '{s.param.!.name}', and here that is '{w.mods[g.what.unit].span_text(g.what)}', which gives nothing back by itself"
    ));
}

/// 整个包都查完了（改了几个函数、重查过也是）：分配器是参数收来的那些，看有没有人给过一份份放的
pub fn settle(w: *World) void {
    for *s in w.spills.items {
        const g = given_each(w, s.param.!) ?? continue;
        say(w, s, g);
        if (w.last) |i| w.diags.items[i].whole = true;
    }
}

// 顺着调用往回找：p 收到过一份份放的分配器，在哪给的
fn given_each(w: *World, p: *const Local) ?hir.Given {
    var seen: RawList(*const Local) = .{};
    defer seen.deinit(w.a);
    seen.push(w.a, p);
    var i: usize = 0;
    while (i < seen.items.len) : (i += 1) {
        for g in w.given.items {
            if (g.to != seen.items[i]) continue;
            const from = g.from ?? return g;
            if (!seen.items.contains(from)) seen.push(w.a, from);
        }
    }
    return null;
}
