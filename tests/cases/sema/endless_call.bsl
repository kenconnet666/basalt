// 每条路都先调到自己：S129。有一条路能先出去的不算
import std.io;

const P = struct {
    x: i32,

    pub fn shown(self: *const P, wide: bool) i32 { return self.shown(!wide) + 1; } // #error(S129): 'shown' always calls itself here

    pub fn operator==(a: P, b: P) bool { return a == b; } // #error(S129): 'operator==' always calls itself here

    pub fn deep(self: *const P, n: u32) i32 {
        const more = if (n > 3) self.deep(n - 1) else self.deep(n + 1); // #error(S129): 'deep' always calls itself here
        return more;
    }
};

fn fact(n: u64) u64 { return if (n < 2) 1 else n * fact(n - 1); }

fn down(n: u32) void {
    if (n == 0) return;
    down(n - 1);
}

fn checked(n: u32) !u32 {
    if (n > 100) return error.too_big;
    return try checked(n + 1) + 1;
}

fn asks(n: u32) !u32 {
    const m = try once(n); // 出错就先出去了
    return try asks(m);
}

fn once(n: u32) !u32 { return if (n == 9) error.done else n + 1; }

fn each(xs: []const u32) u32 {
    for x in xs { if (x == 0) return 0; }
    return each(xs[1..]);
}

fn found(xs: []const u32) bool { return xs.len != 0 and (xs[0] == 7 or found(xs[1..])); }

fn both(n: i32) i32 {
    switch (n) {
        0 => return both(1), // #error(S129): 'both' always calls itself here
        else => return both(n - 1)
    }
}

pub fn main() void {
    const p = P{ .x = 1 };
    io.println($"{p.shown(true)} {p == p} {p.deep(1)} {fact(5)} {found(&.{7})} {each(&.{0})}");
    down(3);
    _ = both(1);
    _ = checked(1) catch 0;
    _ = asks(1) catch 0;
}
