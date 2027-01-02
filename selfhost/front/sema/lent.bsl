//*
经函数转了一手的地址（S031，safety.md 第 2.1 节；2027-01-02 自己定的）：

    fn tail(s: []const u8) []const u8 { return s[1..]; }  // 给回来的总是交进去的那一段
    var buf: [64]u8 = undefined;
    return tail(&buf);                                     // 指着 buf，函数一返回就没了
    return try fmt.buf_print(&buf, $"{n}");                // 同上

直接交出去的（&x、buf[0..n]）由 reach.bsl 当场看出来；隔着一个函数的要等两边的体都查完：
- 查一个函数的体时，记下它每一条 return 给的是从哪个参数来的（returns）：参数自己、由它切出来的一段、它指着的东西里面的地址，
  或者又是别的函数从那个参数给回来的；
- 交出去的值是一次调用、实参指着局部的东西，也先记着（handed_out）；
- 查完整个程序再对（settle）：每一条 return 给的都从同一个参数来，才算“总是给回来”。null、错误、字面量不算一条。

看不准的不报：有一条给的是别的东西（空了就另分配一份）；地址是从结构体的字段里读出来的（list.items：指着哪看列表）；
装进结构体再给的（迭代器、惰性的序列）；经函数指针、接口调的。存进容器的（words.push(buf[0..n].trim())）由 dangling.bsl 定活不活得过，
真给回来的才说（S130）；出了里层的块再读的还没接上。
*//
import std.core.collections.{RawList, Set};
import std.core.fmt;
import std.core.mem;
import basalt.syntax.ast;
import .hir;
import .hir.{Origin, Via};
import .types.{Type};
import .body.{Body};
import .checker.{World};
import .given_back;
import .reach;
import .reach.{carries_address, place_local};

// 一个值的来路：一路（if 的一支、??、循环里又赋的）一项，一项里是几个候选（一次调用的几个实参）
pub const Trace = struct {
    b: *Body,
    @arena a: mem.Allocator,
    leaking: bool, // 在找指着这个函数的局部的；不然是找从参数来的
    leaving: []const hir.Leaving = &.{}, // 也找从这几个来的（given_back.bsl）
    alts: RawList([]const Origin) = .{},
    vague: bool = false, // 有一路说不清
    seen: RawList(*const hir.Local) = .{},

    pub fn walk(self: *Self, e: *hir.Expr, via: []const Via) void {
        switch (e.data) {
            .opt_none, .err_wrap_err, .str, .const_slice, .undef => {}, // 没给地址，或者给的一直在
            .opt_wrap, .err_value => |x| self.walk(x, via),
            .err_wrap_ok => |x| if (x) |v| self.walk(v, via),
            .opt_value => |o| self.walk(o.opt, via),
            .make_iface => |m| self.walk(m.ptr, via),
            .stmt_expr => |x| if (x.value) |v| self.walk(v, via),
            .cast => |c| switch (c.kind) {
                .array_ptr_to_slice, .slice_to_const, .slice_ptr, .ptr_cast, .const_cast => self.walk(c.value, via),
                else => self.vague = true,
            },
            .if_expr => |x| for side in .{ x.then, x.otherwise } {
                if (side.ty.data != .noreturn) self.walk(side, via);
            },
            .slice => |s| if (s.base.ty.data == .array) self.place(s.base, via) else self.walk(s.base, via),
            .addr_of => |p| self.place(p, via),
            .field => |f| {
                const own = if (self.leaving.len == 0) null else given_back.owned_items(self.b, f);
                if (own) |l| if (self.awaited(l)) { self.found(.{ .root = l, .storage = false, .via }); return; };
                if (reach.part_of(e)) |x| self.walk(x, via) else self.vague = true;
            },
            .local => |l| self.local(l, via),
            .call => |c| self.call(c, via),
            .struct_init, .array_init => |xs| {
                if (!self.leaking) { self.vague = true; return; }
                for x in xs { if (carries_address(x.ty)) self.walk(x, via); }
            },
            .union_init => |u| if (self.leaking) { if (u.payload) |x| self.walk(x, via); } else { self.vague = true; },
            else => self.vague = true,
        }
    }

    // 位置的地址：局部变量自己的存储，或者经一个地址到的——跟着那个地址
    fn place(self: *Self, p: *hir.Expr, via: []const Via) void {
        if (place_local(p)) |l| { self.found(.{ .root = l, .storage = true, .via }); return; }
        switch (p.data) {
            .deref => |d| self.walk(d, via),
            .index => |i| if (i.base.ty.data in .{ .slice, .pointer }) self.walk(i.base, via)
                else self.place(i.base, via),
            .field => |f| if (f.base.ty.data == .pointer) self.walk(f.base, via) else self.place(f.base, via),
            .payload => |x| self.place(x.base, via),
            .opt_value => |o| self.place(o.opt, via),
            else => self.vague = true,
        }
    }

    // 有一条 defer 等着放它
    fn awaited(self: *const Self, l: *const hir.Local) bool {
        return self.leaving.any(|x| => x.l == l and !x.area);
    }

    fn local(self: *Self, l: *hir.Local, via: []const Via) void {
        if (self.awaited(l)) { self.found(.{ .root = l, .storage = false, .via }); return; }
        if (l.is_param and !l.pasted_param) { self.found(.{ .root = l, .storage = false, .via }); return; }
        if (self.seen.items.contains(l)) return; // 循环里 rest = rest[1..]：绕回自己的不算一路
        self.seen.push(self.a, l);
        defer _ = self.seen.pop();
        if (l.points_to) |x| { self.found(.{ .root = x, .storage = true, .via }); return; }
        if (l.from.items.len == 0) { self.vague = true; return; }
        // 交出去的看最后一次赋的（同 reach.bsl）；编译器造的结果变量（switch、贴进来的函数的）每一支都算
        const given = if (self.leaking and l.is_mut and !l.hidden) l.from.items[^1..] else l.from.items;
        for x in given { self.walk(x, via); }
    }

    fn call(self: *Self, c: hir.Call, via: []const Via) void {
        var out: RawList(Origin) = .{};
        if (!c.callee.is_extern and c.callee.params.len == c.args.len) for arg, p in c.args, c.callee.params {
            if (!hands_address(p.ty)) continue;
            const next = mem.alloc(self.a, Via, via.len + 1);
            mem.copy(next[0..via.len], via);
            next[via.len] = .{ .func = c.callee, .param = p };
            var inner = Trace{
                .b = self.b,
                .a = self.a,
                .leaking = self.leaking,
                .leaving = self.leaving,
                .seen = self.seen
            };
            inner.walk(arg, next);
            if (self.leaking) { for alt in inner.alts.items { out.append_slice(self.a, alt); } }
            else if (!inner.vague and inner.alts.items.len == 1) out.append_slice(self.a, inner.alts.items[0]);
        };
        if (out.items.len == 0) self.vague = true else self.alts.push(self.a, out.items);
    }

    fn found(self: *Self, o: Origin) void {
        const one = mem.alloc(self.a, Origin, 1);
        one[0] = o;
        self.alts.push(self.a, one);
    }
};

// 交进来的是一个地址（不看结构体里装着的）
fn hands_address(t: *const Type) bool {
    return switch (t.data) { .pointer, .slice, .interface_ => true, .optional => |x| hands_address(x), else => false };
}

/// l 放进了一个值（声明、赋值）：以后看它从哪来
pub fn put(b: *Body, l: *hir.Local, e: *hir.Expr) void {
    if (carries_address(l.ty) and b.x.c.w.shadowing == 0) l.from.push(b.al(), e);
}

/// return v（不是贴进调用处的）：记下给的是哪个参数来的。编译期走不到、只是试着查的那些语句里的不算：这个实例没有那一句，
/// 记下了收尾时会去查它调的函数，拿着这一支不会有的类型报错（if (T == []const u8) return …; return mem.int_at(T, …)）
pub fn returns(b: *Body, v: *hir.Expr) void {
    const f = b.func ?? return;
    if (b.x.c.w.shadowing != 0 or !carries_address(v.ty) or (f.lends != null and f.lends.never)) return;
    if (!f.params.any(|p| => hands_address(p.ty))) return;
    const w = b.x.c.w;
    if (f.lends == null) f.lends = mem.new(w.a, hir.Lends{});
    var t = Trace{ .b, .a = w.a, .leaking = false };
    t.walk(v, &.{});
    for alt in t.alts.items {
        if (t.vague) break;
        if (alt.any(|o| => !o.storage and f.params.any(|p| => p == o.root))) f.lends.alts.push(w.a, alt)
        else t.vague = true;
    }
    if (t.vague) f.lends.never = true;
}

/// v 交出了这个函数（reach.check_escape：没有当场看出来的）：里面有没有经函数给回来的局部的地址
pub fn handed_out(b: *Body, v: *hir.Expr, key: []const u8, at: ast.Span) void {
    const o = given_back_by(b, v) ?? return;
    b.x.c.w.leaks.push(b.x.c.w.a, .{
        .func = b.func.!,
        .key,
        .origin = o,
        .at = b.at(at),
        .copies = gives_slice(v.ty)
    });
    b.lends_out = true;
}

/// v 里经函数给回来的、可能指着这个函数的局部的那个地址；没有是 null
pub fn given_back_by(b: *Body, v: *hir.Expr) ?Origin {
    if (!carries_address(v.ty)) return null;
    var t = Trace{ .b, .a = b.x.c.w.a, .leaking = true };
    t.walk(v, &.{});
    for alt in t.alts.items {
        for o in alt { if (o.storage and o.via.len != 0) return o; }
    }
    return null;
}

// 给的是一段（!T、?T 看里面的）：抄一份就没事了
fn gives_slice(t: *const Type) bool {
    return switch (t.data) {
        .slice => true, .optional => |x| gives_slice(x), .error_union => |x| gives_slice(x.payload), else => false
    };
}

/// 给同一个地方赋了别的：前面记的不算了
pub fn replaced(b: *Body, key: []const u8) void {
    if (!b.lends_out) return; // 单子是整个程序的：这个函数没记过就不翻
    const all = &b.x.c.w.leaks;
    var n: usize = 0;
    for x in all.items {
        if (x.func == b.func and x.key == key) continue;
        all.items[n] = x;
        n += 1;
    }
    all.truncate(n);
}

/// 查完了所有函数体：沿着调用对一遍，报出来。每次（增量重查以后也是）从记下的那些重新算
pub fn settle(w: *World) void {
    if (w.leaks.items.len == 0) return;
    const on_way = on_the_way(w);
    for f in on_way {
        const known = f.lends != null and !f.lends.never and f.lends.alts.items.len != 0;
        for p in f.params { p.lent = known and hands_address(p.ty); }
    }
    var again = true;
    while (again) { // 先都当是，有一条不是的去掉，到没有变的为止
        again = false;
        for f in on_way {
            for p in f.params {
                if (!p.lent or f.lends.!.alts.items.all(|alt| => alt.any(|o| => o.root == p and holds(&o)))) continue;
                p.lent = false;
                again = true;
            }
        }
    }
    var live: ?Set(*hir.Function) = null;
    defer if (live) |*x| x.deinit(w.a);
    for *x in w.leaks.items {
        const f = x.func;
        if (f.guessed or f.moot or hir.compile_time_sig(f) or !holds(&x.origin)) continue;
        if (f.ct_called) { // 编译期跑过的：运行时也走得到才报
            if (live == null) live = reach.runtime_live(w);
            if (!live.contains(f)) continue;
        }
        const l = x.origin.root;
        if (x.said.len != 0) {
            w.mods[x.at.unit].warn("S130", x.at, x.said);
            if (w.last) |i| w.diags.items[i].whole = true;
            continue;
        }
        if (x.freed) |at| {
            w.add(.error_, "S031", x.at, fmt.alloc_print(
                w.a,
                $"'{x.origin.via[0].func.display.before("(")}' gives back what it's handed, and the 'defer' releases that, '{l.name}', before the caller sees it: give back a copy, '….dupe(a)'"
            ));
            if (w.last) |i| w.diags.items[i].whole = true;
            w.note(at, fmt.alloc_print(w.a, $"'{l.name}' is released here"));
            continue;
        }
        const what = if (l.hidden) "a temporary on this function's stack"
            else fmt.alloc_print(
                w.a, $"'{l.name}', a {if (l.is_param) "parameter" else "local variable"} of this function"
            );
        const how = if (x.copies) ": give back a copy, '….dupe(a)', or let the caller hand in the room" else "";
        w.add(.error_, "S031", x.at, fmt.alloc_print(
            w.a,
            $"'{x.origin.via[0].func.display.before("(")}' gives back what it's handed, and that points into {what}, so it can't be {if (x.key.len == 0) "returned" else "stored outside this function's frame"} (it's gone when the function returns){how}"
        ));
        if (w.last) |i| w.diags.items[i].whole = true;
        if (!l.hidden) w.note(l.span, fmt.alloc_print(w.a, $"'{l.name}' is declared here"));
    }
}

fn holds(o: *const Origin) bool {
    return o.via.all(|v| => v.param.lent);
}

// 记下的那些经过的函数，连同它们又经过的：体还没查的（依赖包里的，用到了才查）现在查
fn on_the_way(w: *World) []const *hir.Function {
    var out: RawList(*hir.Function) = .{};
    var known: Set(*hir.Function) = .{};
    defer known.deinit(w.a);
    const meet = |vs: []const Via| => {
        for v in vs { if (known.put(w.a, v.func)) out.push(w.a, v.func); }
    };
    for *x in w.leaks.items { meet(x.origin.via); }
    var i: usize = 0;
    while (i < out.items.len) : (i += 1) {
        const f = out.items[i];
        reach.want(w, f);
        drain(w);
        if (f.lends) |x| { for alt in x.alts.items { for o in alt { meet(o.via); } } }
    }
    return out.to_owned_slice(w.a);
}
