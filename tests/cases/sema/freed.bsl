// 放掉以后又用、放两次、放错了地方（S132）；列表长了还拿着旧的指针（S130）（freed.bsl）
import std.core.collections.{HashMap, List, RawList};
import std.core.mem;
import std.core.seq;

const P = struct { n: u32 = 0, left: ?u32 = null };

fn read_after(a: mem.Allocator, s: []const u8) u8 {
    const t = s.dupe(a);
    mem.free(a, t);
    return t[0]; // #error(S132): 't' is used here, and what it points at has been given back already
}

fn piece_after(a: mem.Allocator, s: []const u8) u8 {
    const t = s.dupe(a);
    const u = t[1..];
    mem.free(a, t);
    return u[0]; // #error(S132): 'u' is used here
}

fn object_after(a: mem.Allocator) u32 {
    const p = mem.new(a, P{});
    mem.destroy(a, p);
    return p.n; // #error(S132): 'p' is used here
}

fn twice(a: mem.Allocator, s: []const u8) void {
    const t = s.dupe(a);
    mem.free(a, t);
    mem.free(a, t); // #error(S132): 't' is freed a second time here
}

fn twice_by_defer(a: mem.Allocator, s: []const u8) void {
    const t = s.dupe(a);
    defer mem.free(a, t); // #error(S132): this 'defer' frees 't' again when the block is left: it's freed already
    if (t.len == 3) {
        mem.free(a, t);
        return;
    }
    _ = t[0];
}

fn both_ways(a: mem.Allocator, s: []const u8, k: u32) u8 {
    const t = s.dupe(a);
    if (k == 0) mem.free(a, t) else {
        mem.free(a, t);
    }
    return t[0]; // #error(S132): 't' is used here
}

fn stack(a: mem.Allocator) void {
    var b: [8]u8 = undefined;
    b.fill(1);
    mem.free(a, b[0..]); // #error(S132): this isn't what was allocated: 'b' is a variable of this function, on its stack
}

fn literal(a: mem.Allocator) void {
    const t: []const u8 = "abc";
    mem.free(a, t); // #error(S132): this isn't what was allocated: a literal is part of the program
}

fn inside(a: mem.Allocator, s: []const u8) void {
    const t = s.dupe(a);
    mem.free(a, t[1..]); // #error(S132): this isn't what was allocated: it begins further in; free the whole of it
}

fn trimmed(a: mem.Allocator, s: []const u8) void {
    const t = s.dupe(a).trim();
    mem.free(a, t); // #error(S132): this isn't what was allocated: 'trim' gives a piece of it
}

fn grown(xs: *List(P)) void {
    const p = &xs.items[0];
    xs.push(.{});
    p.n = 3; // #error(S130): 'p' points into 'xs', and 'push' may have moved that somewhere else since
}

fn grown_slice(a: mem.Allocator) u32 {
    var xs = List(u32).init(a);
    defer xs.deinit();
    xs.push(1);
    const head = xs.items;
    if (head.len < 3) xs.push(2);
    return head[0]; // #error(S130): 'head' points into 'xs'
}

fn grown_map(a: mem.Allocator) void {
    var m: HashMap(u32, u32) = .{};
    defer m.deinit(a);
    m.put(a, 1, 1);
    const v = m.get_ptr(1) ?? return;
    m.put(a, 2, 2);
    v.* += 1; // #error(S130): 'v' points into 'm', and 'put' may have moved that somewhere else since
}

fn held(xs: *List(P)) void { // 循环拿着元素的地址
    for *x in xs.items {
        if (x.left) |n| xs.push(.{ .n });
        x.n = 1; // #error(S130): 'x' points into 'xs', and 'push' may have moved that somewhere else since
    }
}

fn thinned_list(xs: *List(P)) void {
    for x, i in xs.items, [0..) { if (x.n == 0) _ = xs.remove(i); } // #error(S130): the loop is going over 'xs.items', and 'remove' makes it shorter: the loop still takes as many turns as there were at the start
}

fn emptied_field(a: mem.Allocator, n: *Names) void {
    for *x in n.all.items {
        if (x.n == 9) n.all.clear(); // #error(S130): the loop is going over 'n.all.items', and 'clear' makes it shorter
        _ = a;
    }
}

const Names = struct {
    all: RawList(P) = .{},

    fn first(self: *Names, a: mem.Allocator) void {
        const p = &self.all.items[0].n;
        self.all.push(a, .{});
        p.* = 2; // #error(S130): 'p' points into 'self.all', and 'push' may have moved that somewhere else since
    }
};

fn walked(a: mem.Allocator, m: *HashMap(u32, u32)) void {
    for k, v in m { if (v == 0) m.put(a, k + 1, 1); } // #error(S130): the loop is going over 'm', and 'put' changes it under its feet: note down what to add, and put it in after the loop
}

fn thinned(m: *HashMap(u32, u32)) void {
    for k, v in m { if (v == 0) m.remove(k); } // #error(S130): the loop is going over 'm', and 'remove' changes it under its feet: 'm.retain(|k, v| => …)' keeps the ones it's true for
}

// ---------------------------------------------------------------- 没事的

fn renewed(a: mem.Allocator, s: []const u8) u8 {
    var t = s.dupe(a);
    mem.free(a, t);
    t = s.dupe(a);
    defer mem.free(a, t);
    return t[0];
}
fn on_one_way(a: mem.Allocator, s: []const u8, k: u32) u8 {
    const t = s.dupe(a);
    if (k == 0) { mem.free(a, t); return 0; }
    defer mem.free(a, t);
    return t[0];
}
fn in_turns(a: mem.Allocator, s: []const u8) usize {
    var n: usize = 0;
    for _ in [0..3) {
        const t = s.dupe(a);
        n += t[0];
        mem.free(a, t);
    }
    return n;
}
fn length(a: mem.Allocator, s: []const u8) usize {
    const t = s.dupe(a);
    mem.free(a, t);
    return t.len;
}
fn swapped(a: mem.Allocator, s: []const u8) void { // 换成新的，旧的放掉
    var cur = s.dupe(a);
    defer mem.free(a, cur);
    for _ in [0..3) {
        const next = cur.dupe(a);
        mem.free(a, cur);
        cur = next;
    }
}
fn again(xs: *List(P)) void {
    var p = &xs.items[0];
    xs.push(.{});
    p = &xs.items[0];
    p.n = 3;
}
fn roomy(xs: *List(P)) void {
    xs.ensure_capacity(xs.items.len + 1);
    const p = &xs.items[0];
    xs.push(.{});
    p.n = 3;
}
fn copied(xs: *List(P)) u32 {
    const p = xs.items[0];
    xs.push(.{});
    return p.n;
}
fn once(xs: *List(P)) void { // 推完就不转了
    for x in xs.items { if (x.n == 3) { xs.push(.{}); break; } }
}
fn another(xs: *List(P), ys: *List(P)) void {
    for x in xs.items { if (x.n == 3) ys.push(x); }
}
fn by_number(xs: *List(P)) void {
    for i in [0..xs.items.len) { if (xs.items[i].n == 3) xs.push(xs.items[i]); }
}

fn first_found(xs: *List(P), n: u32) void { // 拿掉就不转了；外面还套着一层也没事
    for _ in [0..n) {
        for x, i in xs.items, [0..) { if (x.n == n) { _ = xs.remove(i); break; } }
    }
}
fn backwards(xs: *List(P)) void {
    for i in seq.range_down(0, xs.items.len) { if (xs.items[i].n == 0) _ = xs.remove(i); }
}
fn stacked(pile: *List(P)) void { // 放进去又拿掉
    for x in pile.items {
        pile.push(x);
        _ = pile.pop();
    }
}
fn first_out(m: *HashMap(u32, u32)) void { // 拿掉就不走了
    for k, v in m { if (v == 0) { m.remove(k); break; } }
}
fn by_value(xs: *List(P)) void { // 每一圈重新取 xs.items，只有长度是开始时记的
    for x in xs.items { if (x.left) |n| xs.push(.{ .n }); }
}
fn taken_over(a: mem.Allocator, all: *RawList(P)) void { // 换成空的：原来那块是自己的了
    const was = all.items;
    all.* = .{};
    all.push(a, .{});
    all.append_slice(a, was);
    mem.free(a, was);
}
fn found_or_new(xs: *List(P), n: u32) void {
    const old: ?*P = if (xs.items.len != 0) &xs.items[0] else null;
    for _ in [0..n) { if (old) |p| p.n = n else xs.push(.{ .n }); }
}

// 每轮一个新的列表：now 指着的是上一轮的那个，往这一轮的里放和它没关系（2027-01-02 写全文搜索时误报过）
fn each_round(@arena a: mem.Allocator, xs: []const u32) usize {
    var now = xs;
    for k in [0 as u32..3) {
        var out = List(u32).init(a);
        for x in now { if (x != k) out.push(x); }
        now = out.items;
    }
    return now.len;
}

pub fn main() void {
    const a = mem.c_allocator();
    var xs = List(P).init(a);
    defer xs.deinit();
    xs.push(.{});
    var n = Names{};
    defer n.all.deinit(a);
    n.first(a);
    var m: HashMap(u32, u32) = .{};
    defer m.deinit(a);
    thinned_list(&xs); emptied_field(a, &n); first_found(&xs, 1); backwards(&xs); stacked(&xs);
    walked(a, &m); thinned(&m); first_out(&m); held(&xs); by_value(&xs); taken_over(a, &n.all); found_or_new(&xs, 1);
    grown(&xs); again(&xs); roomy(&xs); once(&xs); another(&xs, &xs); by_number(&xs);
    twice(a, "a"); twice_by_defer(a, "a"); stack(a); literal(a); inside(a, "ab"); trimmed(a, " a"); grown_map(a); swapped(a, "a");
    _ = .{
        read_after(a, "a"), piece_after(a, "ab"), object_after(a), both_ways(a, "a", 1), grown_slice(a), renewed(a, "a"), on_one_way(a, "a", 1),
        in_turns(a, "a"), each_round(a, &.{ 1, 2 }), length(a, "a"), copied(&xs)
    };
}
