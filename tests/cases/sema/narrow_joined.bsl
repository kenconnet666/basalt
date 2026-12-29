// 有一条路上可能还是空的，if、switch、while 走完以后就不能当非空用
const P = struct { n: i32, next: ?*P = null };

fn one_prong(x0: ?*P, y: *P, k: i32) i32 {
    var x = x0;
    switch (k) { 0 => x = y, else => {} }
    return x.n; // #error(S002): ?*P
}

fn other_prong(x0: ?*P, y: *P, k: i32) i32 {
    var x = x0;
    switch (k) { 0 => x = y, else => return x.n } // #error(S002): ?*P
    return 0;
}

// 判过空的那支里又设成空的了
fn cleared(x0: ?*P, k: bool) i32 {
    var x = x0;
    if (x != null) { if (k) x = null; } else return 0;
    return x.n; // #error(S002): ?*P
}

fn left_early(x0: ?*P, y: *P) i32 {
    var x = x0;
    while (x == null) {
        if (y.n > 3) break;
        x = y;
    }
    return x.n; // #error(S002): ?*P
}

fn one_side(x0: ?*P, y: *P, k: bool) i32 {
    var x = x0;
    if (k) { x = y; } else { x = null; }
    return x.n; // #error(S002): ?*P
}

// defer 在离开那支时跑
fn deferred(x0: ?*P, y: *P, k: bool) i32 {
    var x = x0;
    if (k) { defer x = null; x = y; } else x = y;
    return x.n; // #error(S002): ?*P
}

fn whole_replaced(q: *P, y: *P) i32 {
    if (q.next == null) { q.next = y; q.* = .{ .n = 1 }; }
    return q.next.n; // #error(S002): ?*P
}

// 带标签的 switch 跳回来时可能已经赋过
fn again(x0: ?*P, y: *P, k: i32) i32 {
    var x = x0;
    if (x == null) return 0;
    sw: switch (k) {
        0 => return x.n, // #error(S002): ?*P
        1 => { x = null; continue :sw 0; },
        else => { x = y; },
    }
    return x.n;
}

fn half_way(x0: ?*P, y: *P, k: i32) i32 {
    var x = x0;
    sw: switch (k) {
        0 => { if (y.n > 3) break :sw; x = y; },
        1 => continue :sw 0,
        else => { x = y; },
    }
    return x.n; // #error(S002): ?*P
}

fn pointee(slot: *?*P, k: bool) i32 {
    if (k and slot.* == null) return 0;
    return slot.*.n; // #error(S002): ?*P
}

// 给经过它的一段赋值：不算了；给旁边的字段、它里面的字段赋值：照旧
const Pair = struct { a: ?*P = null, b: ?*P = null, n: i32 = 0 };
const Hold = struct { pair: Pair = .{}, all: []?*P = &.{} };

fn replaced_above(h: *Hold) i32 {
    if (h.pair.a == null) return 0;
    h.pair = .{};
    return h.pair.a.n; // #error(S002): ?*P
}

fn replaced_itself(h: *Hold, y: ?*P) i32 {
    if (h.pair.a == null) return 0;
    .{ h.pair.a, h.pair.n } = .{ y, 3 };
    return h.pair.a.n; // #error(S002): ?*P
}

fn beside(h: *Hold) i32 {
    if (h.pair.a == null) return 0;
    h.pair.b = null;
    h.pair.n = 4;
    h.pair.a.n = 5;
    h.pair.a.next = null;
    h.all[0] = null;
    return h.pair.a.n;
}

fn beside_in_loop(h: *Hold) i32 {
    if (h.pair.a == null) return 0;
    while (h.pair.n < 10) h.pair.n += h.pair.a.n;
    return h.pair.a.n;
}

pub fn main() void {
    var p = P{ .n = 3 };
    var s: ?*P = null;
    _ = one_prong(null, &p, 1) + other_prong(null, &p, 1) + cleared(&p, true) + left_early(null, &p);
    _ = one_side(null, &p, true) + deferred(null, &p, true) + whole_replaced(&p, &p) + again(null, &p, 1);
    _ = half_way(null, &p, 1) + pointee(&s, true);
    var h = Hold{};
    _ = replaced_above(&h) + replaced_itself(&h, &p) + beside(&h) + beside_in_loop(&h);
}
