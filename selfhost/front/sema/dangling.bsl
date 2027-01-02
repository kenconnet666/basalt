//*
存进容器的地址活不过容器（S130，safety.md 第 2.2 节；2026-12-30 自己定的）：

    for name, i in names, [0..) { columns.push(.{ .value = |row| => row[i] }); }   // lambda 的上下文在这一轮的栈上
    while (try next(&buf)) |n| { words.push(buf[0..n]); }                          // 每一项都是同一块 buf

直接赋值的由 S031 管（reach.bsl、statements.bsl 的 note_borrow）；这里管经方法存的：方法标着 @keeps（把实参留在自己里面，标准库的容器都标了），
实参指着局部的东西，拿着它的容器活得更久。报三种：
- 存的是里层 { } 的东西，出了那个块又读容器；
- 容器（或者它里面的切片）返回出去；
- 容器在调用方那边（self.names.push(…)）。
经局部的指针、切片写进堆上的（p.* = .{ .cells = &cells }、rows[0].name = buf[0..n]，同一天）：p、rows 返回出去时报。
mem.dupe、mem.new 抄的也是（2026-12-30）：.rows = mem.dupe(c.a, Row, &rows)，rows 里的 .cells = &cells 还指着栈上的 cells——抄的只是外面一层。
分配器是调用方给的（c.a、参数 a）才看：那份东西是替调用方造的；抄到局部变量里的，返回出去才报。
看不准就不报：之后别人能改这个容器（别的方法、整个重新赋值、&容器 交出去）就当里面的已经拿走了——压栈再弹栈、排好队当场做完的都是这样。
是警告不是错误：同一个函数里别处拿走了，这里看不出。

参数标着 @keeps 的（ui 的 c.on(s, …)、c.act、c.bind：交进来的留到事件来的时候），局部变量的地址交给它就报。
自己收来的又交给这样的参数，自己那个参数也算，传几手都跟得到（handed 记下来，settle 查完整个包再对）：
2026-12-31 界面库里 .color => |col| return g.color(&col, …)，g.color 存进 c.act，release 版改出来的颜色是乱的，隔着一个函数谁也没看见。
*//
import std.core.fmt;
import std.core.mem;
import std.core.collections.{List};
import std.core.text.ascii;
import basalt.syntax.ast;
import .hir;
import .stale;
import .lent;
import .freed;
import .types.{Type};
import .body.{Body};
import .checker.{World};

/// 一次方法调用查完了：args[0] 是接收者。at：这个调用写在哪
pub fn after_call(b: *Body, func: *const hir.Function, args: []const *hir.Expr, at: ast.Span) void {
    if (args.len == 0 or b.paste != null or b.ct_block_depth > 0 or in_type_fn(b)) return;
    if (b.x.c.w.keeps_args) handed(b, func, args);
    freed.note(b, func);
    const method = func.owner != null;
    if (!method and func.decl.name == "free" and std_mem(b, func)) with_zero(b, args[^1], at);
    if (!method and func.decl.name in .{ "dupe", "try_dupe", "new", "try_new" } and std_mem(b, func))
        return copied(b, func.decl.name, args, at);
    if (method and func.keeps) {
        const place = pointed(b, args[0]) ?? return;
        const elements = func.decl.name == "append_slice"; // 存的是那一列的元素
        stale.kept(b, func, place, args[1..], at);
        for v in args[1..] {
            if (if (elements) within(v) else escaping_local(v)) |of| store(b, func, place, v, of, at, elements, null)
            else if (!elements) if (lent.given_back_by(b, v)) |o| store(b, func, place, v, o.root, at, false, o);
        }
        return;
    }
    // 局部的容器把里面的整个交出来：return out.to_owned_slice()、const rows = …，由 returned、adopted 接着看
    // （self.waiting.to_owned_slice()：调用方那边的取空了，照下面的当作拿走了）
    if (method and func.decl.name == "to_owned_slice" and std_collections(b, func))
        if (pointed(b, args[0])) |place| if (place_local(place) != null) return;
    stale.called_again(b, func, args, at);
    const adds = func.decl.name == "get_or_put_copy"; // 只往里加，不清、不拿走
    if (b.loops.items.len != 0 and !adds) for v in args { if (pointed(b, v)) |place| stale.touched(b, place); }
    if (b.kept.items.len == 0 and !b.dead_stores and b.plain_defer_depth == 0) return;
    for v in args { // 能改它的：当作拿走了
        if (pointed(b, v)) |place| let_go(b, place);
        if (writable(v)) |l| forget(b, l, "");
    }
}

// 实参里有局部变量的地址、有自己收来的指针：记下来，收的那个参数留不留着查完整个包才知道
fn handed(b: *Body, func: *const hir.Function, args: []const *hir.Expr) void {
    if (func.decl.is_extern) return;
    const w = b.x.c.w;
    for e, i in args, [0..) {
        if (i >= func.params.len) return;
        const to = func.params[i];
        if (!holds_address(to.ty)) continue;
        const base = hir.Handed{ .func = b.func ?? return, .callee = func, .to, .value = e, .at = e.span };
        if (escaping_local(e)) |of| {
            var h = base;
            h.of = of;
            if (!of.long) w.handed.push(w.a, h);
        }
        each_received(b, e, |from| => { var h = base; h.from = from; w.handed.push(w.a, h); });
    }
}

// 值里装着的、自己的参数收来的地址：参数本身、按值收的结构体里的一个字段；lambda 里用的是外面那个函数的
fn each_received(b: *Body, e: *hir.Expr, found: Fn(*hir.Local) void) void {
    if (!holds_address(e.ty)) return;
    if (b.captured_source(e)) |l| { if (l.is_param) found(l); return; }
    switch (e.data) {
        .local => |l| if (l.is_param) found(l),
        .field => |f| if (f.base.ty.data != .pointer) each_received(b, f.base, found),
        .cast => |c| each_received(b, c.value, found),
        .opt_wrap => |x| each_received(b, x, found),
        .make_iface => |m| each_received(b, m.ptr, found),
        .stmt_expr => |x| if (x.value) |v| each_received(b, v, found),
        .struct_init, .array_init => |xs| { for x in xs { each_received(b, x, found); } },
        else => {},
    }
}

/// 整个包都查完了（改了几个函数、重查过也是）：@keeps 沿着调用往外传到底，局部变量的地址交给了会留着的参数的报出来
pub fn settle(w: *World) void {
    for *h in w.handed.items { if (h.from) |p| p.kept_by = null; }
    var again = w.keeps_args;
    while (again) {
        again = false;
        for *h in w.handed.items {
            const p = h.from ?? continue;
            if (p.keeps or p.kept_by != null or !(h.to.keeps or h.to.kept_by != null)) continue;
            p.kept_by = h.to.kept_by ?? h.callee;
            again = true;
        }
    }
    for *h in w.handed.items {
        const of = h.of ?? continue;
        if (!h.to.keeps and h.to.kept_by == null) continue;
        const what = named(w.a, of, h.value) ?? continue;
        const c = &w.mods[h.at.unit];
        const who = if (h.to.kept_by) |last| fmt.alloc_print(
            w.a, $"'{plain_name(h.callee)}' hands it on to '{plain_name(last)}', which keeps it"
        )
            else fmt.alloc_print(w.a, $"'{plain_name(h.callee)}' keeps what it is given here");
        const begin = of.span.begin as usize;
        const copy = of.span.unit == h.at.unit and begin > 0 and c.src().text[begin - 1] == '|'; // .color => |col|
        const how = if (copy) fmt.alloc_print(
            w.a, $"'|{of.name}|' is a copy; write '|*{of.name}|' and hand over '{of.name}' itself"
        )
            else "give it something that stays (a field of the state, what 'mem.create' makes), or the value itself";
        c.warn(
            "S130", h.at,
            fmt.alloc_print(
                w.a, $"{who} after the call, and this is {what}, gone when '{plain_name(h.func)}' returns: {how}"
            )
        );
        if (w.last) |i| w.diags.items[i].whole = true;
    }
}

// 不带泛型实参的名字：Cx.on，不是 Cx.on(.{ .col: *const Color, … })
fn plain_name(f: *const hir.Function) []const u8 {
    return f.display.before("(");
}

// mem.free(a, z)，z 是带结尾 0 的一段（c.dupe_z 给的）：那个 0 也是要来的，少还一个字节，运行时才说大小不对
fn with_zero(b: *Body, e: *hir.Expr, at: ast.Span) void {
    var x = e;
    while (x.data is .cast c) x = c.value;
    if (x.ty.data is .slice s) if (s.zero_end) rep(
        b, "S002", at,
        $"{tname(b, x.ty)} ends in a 0 that was allocated with it, and 'mem.free' would leave it out: give it back with 'c.free_z(a, …)' (import std.core.c)"
    );
}

/// lhs = rhs 写进了局部的指针、切片指着的地方（p.*、p.cells、rows[i]）：rhs 里有局部的地址就记在那个变量上
pub fn stored(b: *Body, lhs: *hir.Expr, rhs: *hir.Expr, at: ast.Span) void {
    if (b.paste != null or b.ct_block_depth > 0 or in_type_fn(b)) return;
    const l = through(lhs) ?? return;
    const left = b.x.c.span_text(lhs.span);
    forget(b, l, left);
    const of = escaping_local(rhs) ?? return;
    if (of.long or of == l or of.depth > l.depth) return; // 里层块的由 note_borrow 记（S031）
    const r = mem.create(b.al(), hir.Kept);
    r.* = .{ .holder = l, .key = left, .of, .value = rhs, .by = left, .at, .direct = true };
    b.kept.push(b.al(), r);
}

// 直接写进 l 指着的东西里的不算了；left 不空时只是那一处（又写了别的）
fn forget(b: *Body, l: *const hir.Local, left: []const u8) void {
    var n: usize = 0;
    for r in b.kept.items {
        if (r.direct and r.holder == l and (left.len == 0 or overlaps(r.key, left))) continue;
        b.kept.items[n] = r;
        n += 1;
    }
    b.kept.truncate(n);
}

// 位置经哪个局部的指针、切片到的；参数的不算（那一处就报 S031 了）
fn through(p: *hir.Expr) ?*hir.Local {
    return switch (p.data) {
        .field => |f| if (f.base.ty.data == .pointer) pointer_local(f.base) else through(f.base),
        .index => |i| if (i.base.ty.data in .{ .array, .vector }) through(i.base) else pointer_local(i.base),
        .payload => |pl| through(pl.base),
        .opt_value => |o| through(o.opt),
        .deref => |d| pointer_local(d),
        else => null,
    };
}

fn pointer_local(e: *hir.Expr) ?*hir.Local {
    return switch (e.data) {
        .local => |l| if (l.is_param or l.hidden) null else l.element_of ?? l,
        .cast => |c| pointer_local(c.value),
        else => null,
    };
}

// 交出去以后别人能经它改东西的局部指针、切片
fn writable(e: *hir.Expr) ?*hir.Local {
    const l = pointer_local(e) ?? return null;
    return switch (l.ty.data) {
        .pointer => |p| if (p.is_const) null else l,
        .slice => |s| if (s.is_const) null else l,
        else => null,
    };
}

// mem.dupe(c.a, Row, &rows)：rows 的元素指着局部的东西；mem.new(c.a, Row{ .cells = &cells }) 的那个值
fn copied(b: *Body, name: []const u8, args: []const *hir.Expr, at: ast.Span) void {
    const from = args[args.len - 1];
    const of = (if (name.ends_with("dupe")) within(from) else escaping_local(from)) ?? return;
    if (of.long or !from_caller(args[0])) return;
    const r = mem.create(b.al(), hir.Kept);
    const by = fmt.alloc_print(b.al(), $"mem.{name}");
    r.* = .{ .key = by, .of, .value = from, .by, .at, .copy = true };
    b.kept.push(b.al(), r);
}

pub fn std_mem(b: *Body, func: *const hir.Function) bool {
    return b.x.c.w.prog.units.items[func.unit].prefix.starts_with("std.core.mem");
}

// 一列东西的元素指着哪个局部变量
fn within(e: *hir.Expr) ?*const hir.Local {
    return switch (e.data) {
        .cast => |c| within(c.value),
        .stmt_expr => |x| if (x.value) |v| within(v) else null,
        .slice => |s| if (s.base.ty.data != .array) within(s.base)
            else if (s.base.data is .local l) l.points_to
            else null,
        .addr_of => |p| if (p.data is .local l) l.points_to else null,
        .local => |l| if (l.points_to) |list| list.points_to else null,
        else => null,
    };
}

// 调用方给的：参数，参数里的（c.a、self.a）
fn from_caller(e: *hir.Expr) bool {
    return switch (e.data) {
        .local => |l| l.is_param,
        .field => |f| from_caller(f.base),
        .deref, .addr_of => |x| from_caller(x),
        .cast => |c| from_caller(c.value),
        else => false,
    };
}

/// const rows = mem.dupe(…)、app.rows = mem.dupe(…)（app 是局部变量）：抄的那份归 l 拿着，它自己出不去就不要紧。
/// const rows = out.items、out.to_owned_slice()：out 里的也归 l 了
pub fn adopted(b: *Body, l: *hir.Local, v: *hir.Expr, at: ast.Span) void {
    if (b.kept.items.len == 0) return;
    if (container_in(v)) |from| { if (from != l) for r in b.kept.items { if (r.holder == from) r.holder = l; } }
    for r in b.kept.items {
        if (r.copy and r.holder == null and at.begin <= r.at.begin and r.at.end <= at.end) r.holder = l;
    }
}

pub fn std_collections(b: *Body, func: *const hir.Function) bool {
    return b.x.c.w.prog.units.items[func.unit].prefix.starts_with("std.core.collections");
}

/// 给 place 赋了值：原来记在它（和它里面）上的不算了
pub fn assigned(b: *Body, place: *hir.Expr) void {
    if (b.kept.items.len != 0 or b.dead_stores or b.plain_defer_depth > 0) let_go(b, place);
}

/// 出了一层 { }，most 是还活着的变量最深在第几层：里面的东西没了，存着它们的容器以后不能再读。
/// 块里已经走掉了的（ended）：只扔掉，后面读不到
pub fn leave_block(b: *Body, most: u32, ended: bool) void {
    if (b.kept.items.len == 0) return;
    var n: usize = 0;
    for r in b.kept.items {
        const holder = r.holder ?? {
            b.kept.items[n] = r;
            n += 1;
            continue;
        };
        if (r.of.depth <= b.depth and holder.depth <= b.depth) {
            b.kept.items[n] = r;
            n += 1;
        } else if (!ended and r.of.depth > b.depth and holder.depth <= most and holder.dead_store == null) {
            holder.dead_store = r;
            b.dead_stores = true;
        }
    }
    b.kept.truncate(n);
}

/// 读到了 l：里面还存着已经结束的块里的地址
pub fn read_after(b: *Body, l: *hir.Local, at: ast.Span) void {
    const r = l.dead_store ?? return;
    l.dead_store = null;
    tell(b, r, fmt.alloc_print(b.al(), $"'{l.name}' is read after that block has ended"));
    b.x.c.note(b.at(at), fmt.alloc_print(b.al(), $"'{l.name}' is read here"));
}

/// return v：v 是那个容器、它里面的切片，或者从它要来的一份（list.to_owned_slice()）
pub fn returned(b: *Body, v: *hir.Expr) void {
    if (b.kept.items.len == 0) return;
    const l = container_in(v) ?? return;
    var n: usize = 0;
    for r in b.kept.items {
        if (r.holder != l) {
            b.kept.items[n] = r;
            n += 1;
        } else tell(b, r, fmt.alloc_print(b.al(), $"'{l.name}' is returned from this function"));
    }
    b.kept.truncate(n);
}

/// 函数查完了：还留在调用方那边的
pub fn finish(b: *Body) void {
    for r in b.kept.items { if (r.holder == null) tell(b, r, "what it's stored in outlives this function"); }
    b.kept.truncate(0);
}

fn store(
    b: *Body, func: *const hir.Function, place: *hir.Expr, v: *hir.Expr, of: *const hir.Local, at: ast.Span,
    elements: bool, lent_by: ?hir.Origin
) void {
    if (of.long) return;
    const r = mem.create(b.al(), hir.Kept);
    r.* = .{ .of, .value = v, .by = func.decl.name, .at, .copy = elements, .lent = lent_by };
    if (place_local(place)) |l| {
        if (l == of or l.hidden) return;
        r.holder = l;
    } else {
        r.key = escape_key(b, place);
        if (r.key.len == 0) return;
        for k in b.restores.items { if (overlaps(k, r.key)) return; } // 离开时 defer 会拿走（defer _ = self.stack.pop()）
    }
    b.kept.push(b.al(), r);
}

fn let_go(b: *Body, place: *hir.Expr) void {
    const l = place_local(place);
    const key = if (l == null) escape_key(b, place) else "";
    if (l) |x| x.dead_store = null;
    if (key.len != 0 and b.plain_defer_depth > 0) b.defer_keys.push(b.al(), key);
    var n: usize = 0;
    for r in b.kept.items {
        if (if (l != null) r.holder == l else key.len != 0 and r.holder == null and overlaps(key, r.key)) continue;
        b.kept.items[n] = r;
        n += 1;
    }
    b.kept.truncate(n);
}

// 两个地方一个套着另一个（self 和 self.stack.items）
pub fn overlaps(x: []const u8, y: []const u8) bool {
    const covers: Fn([]const u8, []const u8) bool = |whole, part| => // m 和 m.x、m[i] 是，g 和 groups 不是
        part.starts_with(whole) and (part.len == whole.len or !ascii.is_ident(part[whole.len]));
    return covers(x, y) or covers(y, x);
}

// 能经它改东西的指针（&list、self、list: *List）指着的位置；值、只读的指针是 null
fn pointed(b: *Body, e: *hir.Expr) ?*hir.Expr {
    if (e.ty.data != .pointer or e.ty.data.pointer.is_const) return null;
    return switch (e.data) {
        .addr_of => |x| x,
        .cast => |c| pointed(b, c.value),
        .local, .field => mk(b, e.ty.data.pointer.elem, .{ .begin = e.span.begin, .end = e.span.end }, .{ .deref = e }),
        else => null,
    };
}

// 要交出去的值是哪个局部的容器：它自己、它的字段（list.items）、装着它的（.{ .columns = list.items }）、向它要的一份
fn container_in(v: *hir.Expr) ?*hir.Local {
    switch (v.data) {
        .cast => |c| return container_in(c.value),
        .opt_wrap => |x| return container_in(x),
        .err_wrap_ok => |x| return if (x) |y| container_in(y) else null,
        .struct_init => |xs| {
            for x in xs { if (container_in(x)) |l| return l; }
            return null;
        },
        .call => |c| {
            if (c.args.len != 1 or c.args[0].data != .addr_of or !holds_address(v.ty)) return null;
            return place_local(c.args[0].data.addr_of);
        },
        else => return if (holds_address(v.ty)) place_local(v) else null,
    }
}

// 这种值里有没有地址（切片、指针、函数值……）：list.len() 交出去的只是个数
pub fn holds_address(t: *Type) bool {
    return switch (t.data) {
        .pointer, .slice, .closure, .struct_, .union_, .interface_ => true,
        .optional => |x| holds_address(x),
        .error_union => |x| holds_address(x.payload),
        .array => |x| holds_address(x.elem),
        else => false,
    };
}

fn tell(b: *Body, r: *const hir.Kept, why: []const u8) void {
    const what = named(b.al(), r.of, r.value) ?? return;
    if (r.lent) |o| {
        const w = b.x.c.w;
        const callee = o.via[0].func.display.before("(");
        w.leaks.push(w.a, .{
            .func = b.func.!, .key = "", .origin = o, .at = b.at(r.at), .copies = true,
            .said = fmt.alloc_print(
                w.a, $"'{r.by}' stores what '{callee}' gives back, {what}, and {why}: store a copy, '….dupe(a)'"
            )
        });
        return;
    }
    if (r.copy) return warn(
        b, "S130", r.at,
        $"'{r.by}' copies {if (r.by.ends_with("new")) "the value, not what it points at" else "the elements, not what they point at"}: the copy still holds {what}, and {if (r.holder == null and r.by.starts_with("mem.")) "it's made for this function's caller" else why}: copy that too, 'mem.dupe(a, T, …)' where it's stored in the element"
    );
    var how: []const u8 = "make what it points at with 'mem.create', or store the value itself";
    if (if (r.of.hidden) lambda_of(r.value) else null) |f| {
        var names = List([]const u8).init(b.al());
        for l in f.captured { if (!l.name.starts_with("__")) names.push(l.name); }
        how = fmt.alloc_print(
            b.al(), $"store it with the values in it, '#fn_box(a, [{names.items.join(b.al(), ", ")}] |…| => …)'"
        );
    } else if (r.value.ty.data is .slice s) {
        how = fmt.alloc_print(b.al(), $"store a copy, 'mem.dupe(a, {tname(b, s.elem)}, …)'");
    }
    warn(b, "S130", r.at, $"'{r.by}' stores {what}, and {why}: {how}");
}

// v 里指着 of 的那个地址怎么说；编译器自己造的、说不清的是 null
fn named(@arena a: mem.Allocator, of: *const hir.Local, v: *hir.Expr) ?[]const u8 {
    if (!of.hidden) return fmt.alloc_print(a, $"an address into '{of.name}'{if (of.is_param) ", a parameter" else ""}");
    if (of.name in .{ "__lit", "__elems", "__whole" })
        return "a temporary ('&.{ … }' with runtime values lives until the '}' of its block)";
    return if (lambda_of(v) != null) "a lambda whose context is on this block's stack" else null;
}

// 实参里（.{ .value = |row| => … } 的一项）带着捕获的 lambda
fn lambda_of(e: *hir.Expr) ?*hir.Function {
    switch (e.data) {
        .make_closure => |m| return if (m.ctx != null) m.func else null,
        .cast => |c| return lambda_of(c.value),
        .opt_wrap => |x| return lambda_of(x),
        .stmt_expr => |x| return if (x.value) |v| lambda_of(v) else null,
        .struct_init, .array_init => |xs| {
            for x in xs { if (lambda_of(x)) |f| return f; }
            return null;
        },
        else => return null,
    }
}
