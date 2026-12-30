// #release
// #output: plain 1 2 40
// #output: copy before defer 1, kept 9
// #output: through pointer 1, kept 7
// #output: defer elsewhere 5, log 1
// #output: some 6, none true
// #output: ok 3, failed too_big, cleaned 1
// #output: nested 4 true small
// #output: loop 12
// #output: two 1 2
// #output: arg 11 10
// #output: self 21 20
// #output: closure 33
// #output: array 6 0
// #output: chain 8
// 返回值直接造在调用方给的地方（release 档）：看得见的结果和先算好、再拷一样
import std.io;

const Big = struct {
    a: [12]u64 = #zero([12]u64), n: u64 = 0,

    fn next(self: *const Big) Big {
        var b = self.*;
        b.n += 1;
        b.a[0] = self.n; // 还读得到原来的
        return b;
    }
};

fn plain(n: u64) Big {
    var b = Big{};
    for *x, i in &b.a, [0 as u64 ..) { x.* = i + n; }
    b.n = 40;
    return b;
}

var kept: u64 = 0;

fn deferred() Big { // defer 在返回值算好以后跑：改的是自己那份
    var b = Big{ .n = 1 };
    defer kept = b.n;
    defer b.n = 9;
    return b;
}

fn pointed() Big { // 经指针改也一样
    var b = Big{ .n = 1 };
    const p = &b;
    defer kept = p.n;
    defer p.n = 7;
    return b;
}

var log: u64 = 0;

fn elsewhere() Big { // defer 不碰它
    var b = Big{};
    defer log += 1;
    b.n = 5;
    return b;
}

fn some(n: u64) ?Big {
    var b = Big{ .n = 99 };
    if (n == 0) return null;
    b.n = n;
    return if (n > 100) null else b;
}

var cleaned: u64 = 0;

fn may_fail(n: u64) !Big {
    var b = Big{ .n };
    errdefer cleaned += if (b.n == n) 1 else 100; // 出错时它还是原来的样子
    b.a[3] = n;
    if (n > 10) return error.too_big;
    return b;
}

fn nested(n: u64) !?Big {
    if (n == 0) return null;
    var b = Big{ .n };
    b.a[1] = n;
    if (n > 10) return error.small;
    return b;
}

fn loop(list: []const u64) Big {
    for x in list {
        var b = Big{ .n = x };
        b.a[5] = 2;
        if (x * b.a[5] > 20) return b;
        b.n = 0;
    }
    return .{};
}

fn two(first: bool) Big { // 两个不同的变量：照旧拷
    var x = Big{ .n = 1 };
    var y = Big{ .n = 2 };
    x.a[0] = y.n;
    y.a[0] = x.n;
    return if (first) x else y;
}

fn from_arg(b: *const Big) Big {
    var out = Big{ .n = b.n + 1 };
    out.a[2] = b.n;
    return out;
}

fn captured() Big {
    var b = Big{};
    const add: Fn(u64) void = |n| => b.n += n;
    for i in [0 as u64 .. 3) { add(i * 11); }
    return b;
}

fn squares() [40]u64 {
    var out = #zero([40]u64);
    for i in [0..4) { out[i] = i as u64; }
    out[10] = out[1] + out[2] + out[3];
    return out;
}

pub fn main() void {
    const p = plain(1);
    io.println($"plain {p.a[0]} {p.a[1]} {p.n}");
    const d = deferred();
    io.println($"copy before defer {d.n}, kept {kept}");
    const q = pointed();
    io.println($"through pointer {q.n}, kept {kept}");
    const e = elsewhere();
    io.println($"defer elsewhere {e.n}, log {log}");
    io.println($"some {some(6).!.n}, none {some(0) == null and some(101) == null}");
    const ok = may_fail(3) catch unreachable;
    const bad = if (may_fail(11)) |_| "none" else |x| #error_name(x);
    io.println($"ok {ok.a[3]}, failed {bad}, cleaned {cleaned}");
    const n = (nested(4) catch unreachable).!;
    const err = if (nested(12)) |_| "none" else |x| #error_name(x);
    io.println($"nested {n.a[1]} {(nested(0) catch unreachable) == null} {err}");
    io.println($"loop {loop(&.{ 3, 12, 30 }).n}");
    io.println($"two {two(true).n} {two(false).n}");
    var v = Big{ .n = 10 };
    v = from_arg(&v); // 右边读着左边
    io.println($"arg {v.n} {v.a[2]}");
    v.n = 20;
    v = v.next();
    io.println($"self {v.n} {v.a[0]}");
    io.println($"closure {captured().n}");
    const s = squares();
    io.println($"array {s[10]} {s[39]}");
    var all = [_]Big{ .{}, .{ .n = 7 } };
    all[0] = all[1].next();
    io.println($"chain {all[0].n}");
}
