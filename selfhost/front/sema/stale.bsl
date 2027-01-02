//*
拿着的那一段下一次读就被盖掉了（S130，safety.md 第 2.3 节；2026-12-31 自己定的）：

    while (try in.take_line()) |line| { names.push(line[0..3]); }   // 每一项都指着读缓冲，最后全是同一处的字

有的函数给的是它自己缓冲里的一段（@until_next_call：take_line、take_until、read_line……），再调一次就没了。
那一段、由它切出来的（line[a..b]、line.trim()、line.split(" ") 的每一项）叫“过路的”，拿着它活过下一次调用的报出来：
- 循环里存进循环外面的容器（@keeps 的 push、put）、循环外面的结构体的字段；
- 循环里赋给外面的变量，下一轮（赋值以前）、循环以后又读它（if (line == last) …; last = line;）；
- 同一处又调了一次以后，还读上一次的。

从一个区要来的（json.parse(Value, scratch.allocator(), line)）也是过路的：scratch.reset() 就是“下一次调用”。每一轮收一次区、
把那一轮算出来的键存进循环外面的表，是同一个错（2026-12-31 写小工具时撞到）。只认一个分配器的调用、结果不是单个指针的
（find(scratch, items, name) ?*Item 多半指着 items）。

看不准就不报：存完就离开循环的（break、return）；这个循环里别处还动过那个容器的（parts.clear()、交给别人了）——每一轮重新填；
在里层的一支里又调了一次、出了那一支再读的。经自己的函数切出来的（parse(line)）看不出。
*//
import std.core.fmt;
import std.core.mem;
import std.core.collections.{List};
import basalt.syntax.ast;
import .hir;
import .hir.{Passing};
import .types.{Type};
import .body;
import .body.{Body};

/// l 拿到了 init：声明（depth 是 l 自己的那一层）、赋值（现在这一层）
pub fn holds(b: *Body, l: *hir.Local, init: *hir.Expr, depth: u32) void {
    l.over = null;
    l.area = area_of(b, init);
    const p = passing_in(b, init);
    l.passing = p;
    if (p == null) return;
    // 要来的那一次先放在编译器自己的临时变量里，从头一个有名字的算起
    if (!l.hidden and (p.root == null or p.root.hidden)) {
        const own = mem.create(b.al(), Passing);
        own.* = p.*;
        own.root = l;
        own.depth = depth;
        l.passing = own;
    }
    b.passers.push(b.al(), l);
}

/// 又调了一次给“过路的”的函数：同一处上一次给的，从这里起读到的已经是别的字
pub fn called_again(b: *Body, func: *const hir.Function, args: []const *hir.Expr, at: ast.Span) void {
    const area = func.decl.name == "reset" and func.owner != null and std_mem(b, func);
    if (!(area or func.until_next_call) or b.stepping) return;
    const key = if (area) place_text(b, args[0]) else source_key(b, args);
    if (area) {
        if (b.loops.items.len != 0) b.area_resets.push(b.al(), .{ .area = key, .loops = b.loops.items.len });
        if (b.defer_depth != 0) return; // 出去的时候才收
    }
    for l in b.passers.items {
        if (l.passing) |p| if ((if (area) p.area else p.key) == key and (area or p.area.len == 0) and l.over == null) {
            l.over = mem.new(b.al(), hir.Over{ .at = at, .depth = b.depth });
            b.overs.push(b.al(), l);
        };
    }
}

/// 读到了 l，它拿着的那一段已经被盖掉了
pub fn read_over(b: *Body, l: *hir.Local, at: ast.Span) void {
    const o = l.over ?? return;
    const p = l.passing ?? return;
    l.over = null;
    if (b.paste != null) return;
    if (p.area.len != 0) {
        warn(
            b, "S130", at,
            $"'{l.name}' was allocated from '{p.area}', and '{p.area}.reset()' has taken it back: {copied_how(b, l.ty)} before that"
        );
        return b.x.c.note(
            b.at(o.at), if (o.kept) "it was kept here, for longer than one turn of the loop" else "it's reset here"
        );
    }
    warn(
        b, "S130", at,
        $"'{l.name}' still points into the buffer that '{p.from.decl.name}' reads into, and a later call has written over it: {copied_how(b, l.ty)}"
    );
    b.x.c.note(
        b.at(o.at),
        if (o.kept) "it was kept here, for longer than one turn of the loop"
        else fmt.alloc_print(b.al(), $"'{p.from.decl.name}' is called again here")
    );
}

/// 存进了容器（@keeps 的方法）：place 是那个容器，values 是存进去的
pub fn kept(b: *Body, func: *const hir.Function, place: *hir.Expr, values: []const *hir.Expr, at: ast.Span) void {
    if (b.loops.items.len == 0) return;
    for v, i in values, [0..) {
        // append_slice 存的是一个个元素：字节、数抄过去就完了，里面没有地址（一行行攒进 List(u8)）
        if (func.decl.name == "append_slice" and v.ty.data is .slice s and !holds_address(s.elem)) continue;
        const p = passing_in(b, v) ?? continue;
        if (!record(b, place, p, v.ty, at)) continue;
        b.overwrites.items[^1].key_kept = func.decl.name == "get_or_put" and i == 1 and v.ty.data == .slice;
        return;
    }
}

/// lhs = rhs（查过 rhs、还没当成新的值）
pub fn assigned(b: *Body, lhs: *hir.Expr, rhs: *hir.Expr, at: ast.Span) void {
    const p = passing_in(b, rhs);
    if (p == null) { touched(b, lhs); return; }
    if (b.loops.items.len == 0 or !holds_address(lhs.ty)) return;
    const l = if (lhs.data is .local x) x else null;
    if (l == null) { _ = record(b, lhs, p, rhs.ty, at); return; }
    if (p.root == null) return; // 刚要来的（line = try in.take_line()）：是新的
    const i = renewed_by(b, p) ?? return;
    const loop = &b.loops.items[i];
    if (l.hidden or l.is_param or l.depth > loop.outside) return;
    // 这一轮里、赋值以前读过它：下一轮读到的是盖掉以后的字；没有就看循环以后读不读
    b.overwrites.push(b.al(), .{
        .holder = l, .from = p, .ty = rhs.ty, .at, .depth = b.depth, .loop = i, .outer = l.depth,
        .read = l.last_read >= loop.from and l.last_read < at.begin
    });
}

// place（容器、字段）活得比那一层循环的一轮久：先记着，循环查完了再说
fn record(b: *Body, place: *hir.Expr, p: *const Passing, ty: *Type, at: ast.Span) bool {
    const i = renewed_by(b, p) ?? return false;
    const near = nearest(place);
    const l = if (near) |x| pointed(x) else null;
    if (if (l != null) l.hidden or l.depth > b.loops.items[i].outside else escape_key(b, place).len == 0) return false;
    b.overwrites.push(b.al(), .{
        .key = if (l != near and l != null) l.name else place_text(b, place), .from = p, .ty, .at, .depth = b.depth,
        .loop = i,
        .outer = if (l != null) l.depth else 0
    });
    return true;
}

// 存进去的那个容器写着哪个变量：l.push(x) 里 l 是 *List 的，place 是 l.*
fn nearest(place: *hir.Expr) ?*hir.Local {
    if (place_local(place)) |l| return l;
    const behind = if (place.data is .deref d) d else return null;
    const l = place_local(behind) ?? return null;
    return if (pointed(l) != l) l else null;
}

// 经 l 存进去的其实在哪个变量里：for *l in lists 的 l 是这一轮的，指着的 lists 不是
fn pointed(l: *const hir.Local) *const hir.Local {
    var at = l;
    for _ in [0..4) {
        if (at.ty.data != .pointer) break;
        at = at.element_of ?? at.points_to ?? break;
    }
    return at;
}

// 哪一层循环每转一遍就要来新的一段：那一段是在它里面要来的（最里面的那一层）
fn renewed_by(b: *Body, p: *const Passing) ?usize {
    var i = b.loops.items.len;
    while (i > 0) {
        i -= 1;
        const outside = b.loops.items[i].outside;
        if (outside == 0xffff_ffff) continue; // 编译期展开的、带标签的 switch
        if (i < p.loops or outside < p.depth) return i;
    }
    return null;
}

/// 能改 place 的都算动过它（parts.clear()、交给别人了、整个重新赋值）：这个循环里动过的不报
pub fn touched(b: *Body, place: *hir.Expr) void {
    if (b.loops.items.len == 0) return;
    b.touched.push(b.al(), place_text(b, place));
    const l = nearest(place) ?? return;
    if (pointed(l) != l) b.touched.push(b.al(), pointed(l).name);
}

pub fn place_text(b: *Body, place: *hir.Expr) []const u8 {
    return b.x.c.span_text(b.at(.{ .begin = place.span.begin, .end = place.span.end }));
}

/// 出了一层 { }：存完就离开那个循环的不算；里面又要了一次的，出来以后不知道走没走那一支
pub fn leave_block(b: *Body, blk: *hir.Block) void {
    if (b.overs.items.len != 0) {
        var n: usize = 0;
        for l in b.overs.items {
            const o = l.over ?? continue;
            if (!o.kept and o.depth > b.depth) { l.over = null; continue; }
            b.overs.items[n] = l;
            n += 1;
        }
        b.overs.truncate(n);
    }
    if (b.overwrites.items.len == 0) return;
    var out = b.loops.items.len; // 离开到第几层循环外面
    for s in blk.stmts.items {
        if (terminates(s)) { out = 0; break; }
        const x = if (s.data is .break_ j) j else continue;
        for loop, i in b.loops.items, [0..) { if (loop.w == x.target) { out = i; break; } }
        break;
    }
    var n: usize = 0;
    for *r in b.overwrites.items {
        if (r.depth > b.depth) {
            if (r.loop >= out) continue;
            r.depth = b.depth;
        }
        b.overwrites.items[n] = r.*;
        n += 1;
    }
    b.overwrites.truncate(n);
}

/// 一个循环查完了
pub fn close_loop(b: *Body) body.Loop {
    const loop = b.loops.pop().!;
    const i = b.loops.items.len;
    var n: usize = 0;
    for r0 in b.overwrites.items {
        var r = r0;
        const area = r.from.area;
        if (r.loop >= i and area.len != 0 and !b.area_resets.items.any(|x| => x.loops > i and x.area == area)) {
            // 这一层里没收过那个区：看外面一层，存进的东西在那层里头声明的就没事了
            if (i == 0 or r.outer > b.loops.items[i - 1].outside) continue;
            r.loop = i - 1;
        }
        if (r.loop < i) {
            b.overwrites.items[n] = r;
            n += 1;
        } else if (r.holder == null) {
            if (!b.touched.items.any(|x| => overlaps(x, r.key))) tell(b, &r);
        } else if (r.read) tell(b, &r)
        else { // 循环以后再读到它才报
            const l = r.holder;
            l.passing = r.from;
            l.over = mem.new(b.al(), hir.Over{ .at = r.at, .depth = 0, .kept = true });
        }
    }
    b.overwrites.truncate(n);
    if (i == 0) { b.touched.truncate(0); b.area_resets.truncate(0); }
    return loop;
}

fn tell(b: *Body, r: *const hir.Overwritten) void {
    if (b.paste != null) return;
    const how = if (r.key_kept) "'get_or_put_copy' keeps a copy of the key, made when it's new"
        else copied_how(b, r.ty);
    if (r.from.area.len != 0)
        return warn(
            b, "S130", r.at,
            $"this is allocated from '{r.from.area}' and kept in '{if (r.holder) |l| l.name else r.key}', which lives on after '{r.from.area}.reset()' takes it back: {how}"
        );
    const name = r.from.from.decl.name;
    const what = if (r.holder) |l| fmt.alloc_print(
        b.al(), $"'{l.name}' is read again in the next turn of the loop, and by then '{name}'"
    )
        else fmt.alloc_print(
            b.al(), $"this keeps a piece of the buffer that '{name}' reads into, and the next turn of the loop"
        );
    warn(b, "S130", r.at, $"{what} has written over it: {how}");
}

fn copied_how(b: *Body, t: *Type) []const u8 {
    return if (t.data is .slice s) fmt.alloc_print(b.al(), $"keep a copy, 'mem.dupe(a, {tname(b, s.elem)}, …)'")
        else "keep a copy of the text in it, 'mem.dupe(a, u8, …)'";
}

/// e 是从哪个区（一个局部的 Arena）要来的，照写的名字；不是、看不出的是空的
pub fn from_area(b: *Body, e: *hir.Expr) []const u8 {
    if (passing_in(b, e)) |p| return p.area;
    const x = if (e.data is .err_wrap_ok y) y ?? return "" else e; // return xs.to_owned_slice()：xs 是拿那个区造的列表
    const c = if (x.data is .call own) own else return "";
    if (c.callee.decl.name != "to_owned_slice" or c.args.len == 0) return "";
    const p = passing_in(b, c.args[0]) ?? return "";
    return p.area;
}

// e 里有没有过路的一段（没有是 null）；刚要来、还没放进变量的 root 是 null
fn passing_in(b: *Body, e: *hir.Expr) ?*const Passing {
    if (!holds_address(e.ty)) return null;
    return switch (e.data) {
        .local => |l| l.passing,
        .call => |c| if (c.callee.until_next_call)
            mem.new(b.al(), Passing{
                .from = c.callee, .key = source_key(b, c.args), .depth = b.depth, .loops = b.loops.items.len
            })
            else if (area_used(b, c.args, e.ty).len != 0) mem.new(b.al(), Passing{
                .from = c.callee, .key = "", .depth = b.depth, .loops = b.loops.items.len,
                .area = area_used(b, c.args, e.ty)
            })
            else if (c.args.len != 0 and cuts(b, c.callee)) passing_in(b, c.args[0])
            // mem.dupe(a, []const u8, cells)：只抄了外面一层，里面的字还在那块缓冲里
            else if (c.callee.decl.name == "dupe"
                    and std_mem(b, c.callee)
                    and e.ty.data is .slice s
                    and holds_address(s.elem))
            passing_in(b, c.args[^1])
            else null,
        .slice => |s| passing_in(b, s.base),
        .field => |f| passing_in(b, f.base),
        .index => |i| passing_in(b, i.base),
        .cast => |c| passing_in(b, c.value),
        .opt_value => |o| passing_in(b, o.opt),
        .payload => |p| passing_in(b, p.base),
        .deref, .addr_of, .opt_wrap, .err_value, .const_slice => |x| passing_in(b, x),
        .err_wrap_ok => |x| if (x) |v| passing_in(b, v) else null,
        .if_expr => |x| passing_in(b, x.then) ?? passing_in(b, x.otherwise),
        .stmt_expr => |x| if (x.value) |v| passing_in(b, v) else null,
        .struct_init, .array_init => |xs| first_in(b, xs),
        .union_init => |x| if (x.payload) |v| passing_in(b, v) else null,
        else => null,
    };
}

fn first_in(b: *Body, xs: []const *hir.Expr) ?*const Passing {
    for x in xs { if (passing_in(b, x)) |p| return p; }
    return null;
}

// 从头一个实参里切一段出来的：标准库给文字、切片的那些（trim、split_once、split 的 next），不要内存的
pub fn cuts(b: *Body, func: *const hir.Function) bool {
    const prefix = b.x.c.w.prog.units.items[func.unit].prefix;
    if (!prefix.starts_with("std.core.text") and !prefix.starts_with("std.core.collections.slice")) return false;
    return !func.ty.!.data.function.params.any(|p| => is_allocator(p));
}

// 哪一处的缓冲：in.take_line() 是 in；写进自己给的一段里的（in.read_line(&room)）连那一段一起
fn source_key(b: *Body, args: []const *hir.Expr) []const u8 {
    var out = List(u8).init(b.al());
    for x in args {
        if (holds_address(x.ty)) out.print($"{b.x.c.span_text(b.at(.{ .begin = x.span.begin, .end = x.span.end }))},");
    }
    return out.items;
}

// 这个调用的结果是从哪个区要来的：只有一个分配器、它是某个区的（scratch.allocator()）；看不准是空的
fn area_used(b: *Body, args: []const *hir.Expr, ty: *Type) []const u8 {
    var given: ?*hir.Expr = null;
    for x in args {
        if (!is_allocator(x.ty)) continue;
        if (given != null) return "";
        given = x;
    }
    var t = ty;
    while (true) t = switch (t.data) {
        .optional => |x| x, .error_union => |u| u.payload, else => break
    };
    if (given == null or t.data == .pointer and !t.data.pointer.many or is_allocator(t)) return "";
    return area_of(b, given);
}

// e 是哪个区的分配器（照写的 scratch、self.scratch）；不是的是空的
fn area_of(b: *Body, e: *hir.Expr) []const u8 {
    if (!is_allocator(e.ty)) return "";
    return switch (e.data) {
        .local => |l| l.area,
        .cast => |c| area_of(b, c.value),
        .call => |c| if (c.callee.decl.name == "allocator" and c.callee.owner != null and std_mem(b, c.callee))
            place_text(b, c.args[0]) else "",
        else => ""
    };
}

fn is_allocator(t: *const Type) bool {
    return if (t.data is .interface_ it) it.display == "Allocator" else false;
}
