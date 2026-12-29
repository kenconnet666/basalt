// if、switch、while 走完以后，每条走得下来的路上都不是空的变量接着当非空用（syntax.md 第 8 节）；p.* 也缩小
// #output: 3 3 3 3 9 7 3 3
// #output: 5 9
// #output: 0 7
import std.io;

const P = struct { n: i32, next: ?*P = null };

fn filled(x0: ?*P, y: *P) i32 {
    var x = x0;
    if (x == null) { x = y; }
    return x.n;
}

fn replaced(x0: ?*P, y: *P) i32 {
    var x = x0;
    if (x == null or x.n > 5) x = y;
    return x.n;
}

fn one_leaves(x0: ?*P, y: *P, k: bool) i32 {
    var x = x0;
    if (k) { x = y; } else if (x == null) return 0;
    return x.n;
}

fn prongs(x0: ?*P, y: *P, k: i32) i32 {
    var x = x0;
    switch (k) {
        0 => x = y,
        1 => { x = y; },
        else => return 1,
    }
    return x.n;
}

fn captured(x0: ?*P, y: *P, m: ?*P) i32 {
    var x = x0;
    if (m) |v| { x = v; } else x = y;
    return x.n;
}

fn looped(y: *P) i32 {
    var x: ?*P = null;
    var k: i32 = 0;
    while (x == null) {
        k += 1;
        if (k > 3) x = y;
    }
    return x.n + k;
}

fn field(q: *P, y: *P) i32 {
    if (q.next == null) { q.next = y; }
    return q.next.n;
}

fn through(slot: *?*P, y: *P) i32 {
    if (slot.* == null) slot.* = y;
    return slot.*.n;
}

fn cached(slot: *?i32, make: *fn () i32) i32 {
    if (slot.* == null) slot.* = make();
    return slot.* + 0;
}

fn five() i32 {
    return 5;
}

pub fn main() void {
    var p = P{ .n = 3 };
    var q = P{ .n = 9 };
    var none: ?*P = null;
    io.println(
        $"{filled(null, &p)} {replaced(&q, &p)} {one_leaves(null, &p, true)} {prongs(null, &p, 0)} {captured(null, &p, &q)} {looped(&p)} {field(&q, &p)} {through(&none, &p)}"
    );
    var kept: ?i32 = null;
    var had: ?i32 = 9;
    io.println($"{cached(&kept, five)} {cached(&had, five)}");
    var x: ?*P = &p;
    var k: u8 = 0;
    if (x != null) {
        .{ x, k } = .{ null, 7 }; // 右边照左边的类型认；x 又可能是空的了
        io.println($"{if (x) |v| v.n else 0} {k}");
    }
}
