//*
放掉以后又用、放两次、放错了地方（S132），列表长了还拿着旧的指针（S130）。2027-01-02 自己定的，safety.md 第 2.4 节：

    mem.free(a, t);
    return t[0];                                  // 那块内存已经不是它的了
    defer mem.free(a, t); … mem.free(a, t);       // defer 还会再放一次
    mem.free(a, s.trim());                        // 放的不是要来的那一段：堆坏在别处，崩在不相干的地方

    const p = &xs.items[0];
    xs.push(x);                                   // 列表可能搬了家
    p.count += 1;                                 // p 还指着旧的那块
    for x in xs.items { if (x.left) xs.push(…); } // 循环走的也是旧的

前一种只说肯定的：走到这里的每条路上都放掉了。后一种有一条路长过就说——平时地方够、没搬，数据一多才坏，是最难查的那种；先留好了地方的
（ensure_capacity、init_capacity）不说。又赋了值、又取了一遍的从头算。走法在 flow.bsl：bad 是放掉了，hit 是它指着的容器长过。

t 切出来的、抄过去的（const u = t[1..]）跟着 t 一起算；容器照写法认（xs、self.names），是不是同一个别的地方改过不管。看不出的不报：
经自己的函数放的、存在结构体字段里的指针、接口调的。
*//
import std.core.collections.{RawList};
import std.core.fmt;
import .body.{Body};
import .checker.{Span};
import .dangling.{std_mem, std_collections, holds_address};
import .flow.{Walk};
import .hir;
import .hir.{Expr, Local, Stmt};
import .reach.{place_local};
import .stale.{cuts, place_text};
import .types;

const W = Walk(Rules);

// l 跟着谁：of 放掉了它也没了；within 是照写的那个容器，长了它就可能指着旧的
const Tie = struct { l: *Local, of: ?*Local = null, within: []const u8 = "" };

const Rules = struct { // flow.Walk 要的那几个，和它们用的
    ties: RawList(Tie) = .{},
    at: [128]Span = undefined, // 每个号：在哪放掉的、在哪长的
    grew: [128][]const u8 = undefined, // 是哪个方法让它长的
    roomy: RawList([]const u8) = .{}, // 先留好了地方的容器
    filled: RawList([]const u8) = .{}, // 往里放过的

    pub const length_counts = false; // 长度在变量自己那里
    pub const parts_count = true;
    pub fn broke(_: *W) void {}
    pub fn asked(_: *W, _: *const hir.IfaceCall) bool { return false; }
    pub fn part_read(_: *W, _: *Local) void {}
    pub fn taken(w: *W, bits: u128) void { w.now.put(bits); }
    pub fn spot(l: *Local) *u8 { return &l.spot; }

    pub fn declared(w: *W, l: *Local, init: ?*Expr) void {
        if (init) |e| w.read(e);
        another(w, l.name);
        fresh(w, l);
        if (init) |e| tie(w, l, e);
    }

    pub fn assigned(w: *W, l: *Local, rhs: *Expr) void {
        emptied(w, l.name); // xs = .{}：原来那块不归它了
        tie(w, l, rhs);
    }

    // for x in xs.items：每一圈取 xs.items[__i]。让 __i 跟着 xs：拿掉了几个又转回来，长度还是原来的
    pub fn entering(w: *W, body: *Stmt) void {
        const blk = if (body.data is .block own) own else return;
        for s in blk.stmts.items {
            const init = (if (s.data is .var_ v) v.init else null) ?? continue;
            const at = if (init.data is .addr_of p) p else init;
            const x = if (at.data is .index own) own else continue;
            const counter = if (x.index.data is .local l) l else continue;
            if (!counter.hidden or x.base.data != .field) continue;
            const t = source(w, x.base);
            if (t.within.len == 0) continue;
            w.now.maybe |= w.number(counter);
            for *old in w.rules.ties.items { if (old.l == counter) return; }
            w.rules.ties.push(w.b.al(), .{ .l = counter, .within = t.within });
            return;
        }
    }

    pub fn stored(w: *W, place: *Expr, _: *Expr) void { emptied(w, place_text(w.b, place)); }

    // 容器换成了别的、交出去了：指着原来那块的不再跟着它。xs.items = &.{}、all.* = .{} 也是
    fn emptied(w: *W, text: []const u8) void {
        const whole = text.strip_suffix(".items") ?? text.strip_suffix(".*") ?? text;
        for *t in w.rules.ties.items { if (t.within == whole and !is_counter(t.l)) t.within = ""; }
    }

    // 又声明了一个叫 name 的（循环里每轮一个、隔壁的块里同名的）：指着上一个的和这一个没关系，上一个留好的地方也不算这个的
    fn another(w: *W, name: []const u8) void {
        const its: Fn([]const u8) bool = |text| => text.starts_with(name)
            and (text.len == name.len or text[name.len] == '.');
        for *t in w.rules.ties.items { if (!is_counter(t.l) and its(t.within)) t.within = ""; }
        for list in .{ &w.rules.roomy, &w.rules.filled } {
            var n: usize = 0;
            for x in list.items { if (!its(x)) { list.items[n] = x; n += 1; } }
            list.truncate(n);
        }
    }

    // 有了新的值：不管以前怎样，现在是好的
    fn fresh(w: *W, l: *Local) void {
        if (!watched(l)) { w.now.hit &= ~w.bit(l); return; } // 循环的计数：又从头数起
        const one = w.number(l);
        w.now.bad &= ~one;
        w.now.hit &= ~one;
        w.now.maybe |= one;
        w.here |= one;
    }

    fn watched(l: *const Local) bool {
        const t = if (l.ty.data is .optional x) x else l.ty;
        return t.data in .{ .pointer, .slice } or l.hidden and t.data == .struct_ and holds_address(t); // 循环的迭代器
    }

    fn tie(w: *W, l: *Local, e: *Expr) void {
        const all = &w.rules.ties;
        var n: usize = 0;
        for x in all.items { // 旧的值是谁的不算了；跟着旧值走的也散了
            if (x.l == l or x.of == l and x.within.len == 0) continue;
            all.items[n] = .{ .l = x.l, .of = if (x.of == l) null else x.of, .within = x.within };
            n += 1;
        }
        all.truncate(n);
        if (!watched(l)) return;
        var t = source(w, e);
        t.l = l;
        if (t.of != null or t.within.len != 0) all.push(w.b.al(), t);
    }

    // e 里的地址是谁的
    fn source(w: *W, e: *Expr) Tie {
        const nothing = Tie{ .l = undefined };
        switch (e.data) {
            .local => |x| {
                for *t in w.rules.ties.items { if (t.l == x) return .{ .l = x, .of = x, .within = t.within }; }
                return .{ .l = x, .of = if (x.ty.data in .{ .pointer, .slice }) x else null };
            },
            .opt_wrap, .err_value => |x| return source(w, x),
            .err_wrap_ok => |x| return if (x) |v| source(w, v) else nothing,
            .opt_value => |o| return source(w, o.opt),
            .if_expr => |x| { // x ?? y 也是
                if (x.then.ty.data == .noreturn) return source(w, x.otherwise);
                const t = source(w, x.then);
                const plain = t.of == null and t.within.len == 0;
                return if (plain and x.otherwise.ty.data != .noreturn) source(w, x.otherwise) else t;
            },
            .cast => |c| return source(w, c.value),
            .stmt_expr => |x| return if (x.value) |v| source(w, v) else nothing,
            .slice => |s| return if (s.base.ty.data in .{ .slice, .pointer }) source(w, s.base) else nothing,
            .addr_of => |p| return behind(w, p),
            .field => |f| {
                const name = if (f.base.ty.data is .struct_ st) st.fields.items[f.index].name else "";
                return if (name == "items" and types.made_by(f.base.ty, &.{ "List(", "RawList(" })) inside(w, f.base)
                    else nothing;
            },
            .call => |c| {
                if (c.args.len == 0) return nothing;
                if (cuts(w.b, c.callee)) return source(w, c.args[0]);
                const gives = c.callee.owner != null and std_collections(w.b, c.callee) and c.callee.decl.name in .{
                    "get_ptr", "get_or_put", "get_or_put_copy", "first_ptr", "last_ptr", "iter", "get_entry"
                };
                return if (gives) inside(w, place_of(c.args[0]) ?? return nothing) else nothing;
            },
            else => return nothing
        }
    }

    // &p[i]、&p.f、&xs.items[i].name
    fn behind(w: *W, p: *Expr) Tie {
        return switch (p.data) {
            .deref => |d| source(w, d),
            .index => |i| if (i.base.ty.data in .{ .slice, .pointer }) source(w, i.base) else behind(w, i.base),
            .field => |f| if (f.base.ty.data == .pointer) source(w, f.base) else behind(w, f.base),
            .opt_value => |o| behind(w, o.opt),
            .payload => |x| behind(w, x.base),
            else => .{ .l = undefined }
        };
    }

    fn inside(w: *W, place: *Expr) Tie { return .{ .l = undefined, .within = place_text(w.b, place) }; }

    pub fn called(w: *W, c: hir.Call) bool {
        const name = c.callee.decl.name;
        if (c.callee.owner == null) {
            if (!(name in .{ "free", "destroy" }) or c.args.len < 2 or !std_mem(w.b, c.callee)) return false;
            for x in c.args[0..^1] { w.read(x); }
            frees(w, c.args[^1], c.args[^1].span);
            return true;
        }
        if (c.args.len == 0 or !std_collections(w.b, c.callee)) return false;
        const grows = grower(name);
        const place = place_of(c.args[0]) ?? return false;
        const kind = if (place.ty.data is .pointer x) x.elem else place.ty;
        const tables = [_][]const u8{ "HashMap(", "Set(", "ArrayHashMap(", "SortedMap(", "SortedSet(" };
        const takes = taker(name) and types.made_by(kind, &tables);
        const cuts_short = shortener(name) and types.made_by(kind, &.{ "List(", "RawList(" });
        if (!grows
                and !takes
                and !cuts_short
                and !(name in .{ "ensure_capacity", "try_ensure_capacity", "deinit", "to_owned_slice" }))
            return false;
        const text = place_text(w.b, place);
        for x in c.args { w.read(x); }
        if (cuts_short) shorter(w, text, c.args[0].span, name);
        if (grows) w.rules.filled.push(w.b.al(), text);
        if (grows or takes) moved(w, text, c.args[0].span, name, takes)
        else if (name == "deinit") gone(w, text, c.args[0].span)
        else if (name == "to_owned_slice") emptied(w, text)
        else if (!cuts_short) w.rules.roomy.push(w.b.al(), text);
        return true;
    }

    // 长了的容器里的指针：可能还指着旧的那块
    // takes：从表里拿掉，别的不动，只有正走着它的循环会乱
    fn moved(w: *W, text: []const u8, at: Span, name: []const u8, takes: bool) void {
        for t in w.rules.ties.items {
            const walking = t.l.hidden and t.l.ty.data == .struct_; // 循环的迭代器：留好了地方也不行
            if (t.within != text or is_counter(t.l) or !walking and (takes or w.rules.roomy.items.contains(text)))
                continue;
            const one = w.bit(t.l);
            if (w.now.maybe & one == 0) continue; // 到不了、是空的、已经放掉了
            w.now.hit |= one;
            w.rules.at[t.l.spot - 1] = at;
            w.rules.grew[t.l.spot - 1] = name;
        }
    }

    // 变短了：正走着它的循环还照原来的长度转。先放进去又拿掉的（stack.push(x); …; stack.pop();）不算
    fn shorter(w: *W, text: []const u8, at: Span, name: []const u8) void {
        if (name == "pop" and w.rules.filled.items.contains(text)) return;
        for t in w.rules.ties.items {
            if (t.within != text or !is_counter(t.l)) continue;
            w.now.hit |= w.bit(t.l);
            w.rules.at[t.l.spot - 1] = at;
            w.rules.grew[t.l.spot - 1] = name;
        }
    }

    fn is_counter(l: *const Local) bool { return l.hidden and l.ty.data == .int; }

    fn gone(w: *W, text: []const u8, at: Span) void {
        for t in w.rules.ties.items { if (t.within == text and !is_counter(t.l)) kill(w, t.l, at); }
    }

    fn kill(w: *W, l: *Local, at: Span) void {
        const one = w.bit(l);
        if (one == 0) return;
        w.now.bad |= one;
        w.now.maybe &= ~one;
        w.now.hit &= ~one;
        w.rules.at[l.spot - 1] = at;
    }

    // mem.free(a, x)、mem.destroy(a, x)
    fn frees(w: *W, e: *Expr, at: Span) void {
        var x = e;
        while (x.data is .cast c) x = c.value;
        if (wrong(w, x)) |why| {
            if (w.quiet == 0)
                w.b.x.c.warn("S132", at, fmt.alloc_print(w.b.al(), $"this isn't what was allocated: {why}"));
            return; // 一处只说一句：切出来的那段多半跟着整段放掉了
        }
        const l = if (x.data is .local own) own else return w.read(x);
        const one = w.bit(l);
        if (w.now.bad & one != 0) return again(w, l, at, null);
        kill(w, l, at);
        for t in w.rules.ties.items { // 切出来的、抄过去的一起没了
            if (t.of == l) kill(w, t.l, at);
        }
        for t in w.rules.ties.items { if (t.l == l) { if (t.of) |o| kill(w, o, at); } }
    }

    // 放的不是要来的那一段：为什么
    fn wrong(w: *W, e: *Expr) ?[]const u8 {
        switch (e.data) {
            .str, .const_slice => return "a literal is part of the program",
            .addr_of => |p| return if (place_local(p)) |l| on_stack(w, l) else null,
            .slice => |s| {
                if (s.base.ty.data == .array) return if (place_local(s.base)) |l| on_stack(w, l) else null;
                const lo = hir.const_int(s.lo) ?? return null;
                return if (lo > 0) "it begins further in; free the whole of it" else null;
            },
            .call => |c| return if (cuts(w.b, c.callee) and c.args.len != 0 and c.callee.decl.name.starts_with("trim"))
                fmt.alloc_print(
                    w.b.al(), $"'{c.callee.decl.name}' gives a piece of it; keep the whole under a name and free that"
                )
                else null,
            .local => |l| {
                const init = l.init ?? return null; // const 的初值
                if (init.data == .local) return null;
                return wrong(w, init);
            },
            .cast => |c| return wrong(w, c.value),
            else => return null
        }
    }

    fn on_stack(w: *W, l: *const Local) []const u8 {
        return fmt.alloc_print(w.b.al(), $"'{l.name}' is a variable of this function, on its stack");
    }

    fn again(w: *W, l: *Local, at: Span, later: ?Span) void {
        const one = w.bit(l);
        if (w.quiet != 0 or w.told & one != 0) return;
        w.told |= one;
        if (later) |d| {
            w.b.x.c.warn(
                "S132", d,
                fmt.alloc_print(
                    w.b.al(), $"this 'defer' frees '{l.name}' again when the block is left: it's freed already"
                )
            );
        } else w.b.x.c.warn("S132", at, fmt.alloc_print(w.b.al(), $"'{l.name}' is freed a second time here"));
        w.b.x.c.note(w.rules.at[l.spot - 1], fmt.alloc_print(w.b.al(), $"'{l.name}' was freed here"));
    }

    pub fn written(w: *W, l: *Local) void {
        const one = w.bit(l);
        if (l.hidden and w.now.hit & one != 0) tell_moved(w, l, null); // __it.next()：取了它的地址
        w.now.put(one);
    }

    pub fn seen(w: *W, l: *Local, e: *Expr) void {
        const one = w.bit(l);
        if (w.now.hit & one != 0) { tell_moved(w, l, e); w.now.hit &= ~one; }
        if (w.now.bad & one == 0) return;
        w.now.put(one);
        if (w.quiet != 0 or w.told & one != 0) return;
        w.told |= one;
        w.b.x.c.warn(
            "S132", e.span,
            fmt.alloc_print(w.b.al(), $"'{l.name}' is used here, and what it points at has been given back already")
        );
        w.b.x.c.note(w.rules.at[l.spot - 1], "it was given back here");
    }

    fn tell_moved(w: *W, l: *Local, e: ?*Expr) void {
        const one = w.bit(l);
        if (w.quiet != 0 or w.told & one != 0) return;
        w.told |= one;
        const at = w.rules.at[l.spot - 1];
        const name = w.rules.grew[l.spot - 1];
        var within: []const u8 = "";
        for t in w.rules.ties.items { if (t.l == l) within = t.within; }
        if (is_counter(l)) return w.b.x.c.warn("S130", at, fmt.alloc_print(
            w.b.al(),
            $"the loop is going over '{within}.items', and '{name}' makes it shorter: the loop still takes as many turns as there were at the start, and a debug build stops. '{within}.retain(|x| => …)' keeps the ones it's true for, in one go; by number go backwards, 'for i in seq.range_down(0, {within}.items.len)'"
        ));
        if (l.hidden or e == null) {
            const takes = taker(name);
            const how = if (takes) fmt.alloc_print(
                w.b.al(), $"'{within}.retain(|k, v| => …)' keeps the ones it's true for, in one go"
            ) else "note down what to add, and put it in after the loop";
            return w.b.x.c.warn("S130", at, fmt.alloc_print(
                w.b.al(), $"the loop is going over '{within}', and '{name}' changes it under its feet: {how}"
            ));
        }
        w.b.x.c.warn("S130", e.span, fmt.alloc_print(
            w.b.al(),
            $"'{l.name}' points into '{within}', and '{name}' may have moved that somewhere else since: take it again after growing, or make room first with 'ensure_capacity'"
        ));
        w.b.x.c.note(at, fmt.alloc_print(w.b.al(), $"'{within}' grows here"));
    }

    pub fn skips(_: *const Expr) bool { return false; }
    pub fn deferred(_: *W, _: hir.ScopeExit) void {}

    // 走到块尾：这一块的 defer 倒着做
    pub fn closing(w: *W, from: usize) void {
        if (w.now.bad | w.now.maybe == 0) return; // 到不了
        for x in w.exits.items[from..].reversed() { if (!x.on_error) runs(w, x.action); }
    }

    // 离开函数：还没做的全做，算完放回去（别的路还要从这里接着）
    pub fn leaving(w: *W, _: *const Stmt, failed: bool) void {
        const before = w.now;
        for x in w.exits.items.reversed() { if (!x.on_error or failed) runs(w, x.action); }
        w.now = before;
    }

    // defer 的体里直接写着的放
    fn runs(w: *W, s: *const Stmt) void {
        switch (s.data) {
            .block => |b| for x in b.stmts.items { runs(w, x); },
            .expr => |e| {
                const c = if (e.data is .call own) own else return;
                if (c.callee.owner != null
                        or c.args.len < 2
                        or !(c.callee.decl.name in .{ "free", "destroy" })
                        or !std_mem(w.b, c.callee))
                    return;
                var x = c.args[^1];
                while (x.data is .cast y) x = y.value;
                const l = if (x.data is .local own) own else return;
                if (w.now.bad & w.bit(l) != 0) again(w, l, e.span, e.span) else kill(w, l, e.span);
            },
            else => {}
        }
    }
};

// 让列表变短的方法
fn shortener(name: []const u8) bool {
    return name in .{
        "remove", "swap_remove", "pop", "clear", "truncate", "remove_range", "retain", "deinit", "to_owned_slice"
    };
}

// 从表里拿掉的方法
fn taker(name: []const u8) bool { return name in .{ "remove", "remove_entry", "take", "clear" }; }

// 会让容器长大（搬家）的方法
fn grower(name: []const u8) bool {
    return name in .{
        "push", "try_push", "push_n", "push_back", "push_front", "append_slice", "try_append_slice", "add_many",
        "append_int",
        "insert", "insert_slice", "replace_range", "put", "try_put", "put_all", "get_or_put", "get_or_put_copy",
        "try_get_or_put", "print"
    };
}

// 接收者：&xs、指针 self.names 都看它写的那个地方
fn place_of(e: *Expr) ?*Expr {
    var x = e;
    while (x.data is .cast c) x = c.value;
    return if (x.data is .addr_of p) p else if (x.data is .local) x else null;
}

/// 这次调用放东西、动了容器：这个函数查完以后要走一遍
pub fn note(b: *Body, func: *const hir.Function) void {
    if (b.frees) return;
    const name = func.decl.name;
    b.frees = if (func.owner == null) name in .{ "free", "destroy" } and std_mem(b, func)
        else (grower(name) or taker(name) or shortener(name) and name != "deinit") and std_collections(b, func);
}

/// 函数体查完、没有错的
pub fn after_free(b: *Body, body: *hir.Block) void {
    if (b.x.c.w.guessing or !b.frees) return;
    var w = W{ .b, .rules = .{} };
    if (b.func) |f| { for p in f.params { Rules.fresh(&w, p); } }
    w.block(body);
}
