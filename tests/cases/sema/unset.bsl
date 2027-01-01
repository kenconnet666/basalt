// 写了 = undefined、没赋过值就读（S131）：只说肯定的
import std.core.mem;
import std.io;

const P = struct {
    x: i32, y: i32,

    fn set(self: *P, n: i32) void { self.x = n; }
};

fn plain() i32 {
    var x: i32 = undefined;
    return x + 1; // #error(S131): 'x' is read here, and nothing has been put in it yet
}

fn parts() i32 {
    var p: P = undefined;
    var xs: [3]i32 = undefined;
    var n: i32 = undefined;
    n += 1; // #error(S131): 'n' is read here
    return p.x // #error(S131): 'p' is read here
        + xs[0] + n; // #error(S131): 'xs' is read here
}

// 头一圈加到乱的上面
fn sum(xs: []const i32) i32 {
    var s: i32 = undefined;
    for x in xs { s += x; } // #error(S131): 's' is read here
    return s;
}

fn count(n: i32) i32 {
    var i: i32 = undefined;
    while (i < n) : (i += 1) {} // #error(S131): 'i' is read here
    return i;
}

// 没找到的那条路上
fn found(x: ?i32) i32 {
    var n: i32 = undefined;
    const v = x ?? return n; // #error(S131): 'n' is read here
    n = v;
    return n;
}

// 抄一份不算读，用抄来的才算
fn copied() i32 {
    var a: i32 = undefined;
    const b = a;
    a = 1;
    return a + b; // #error(S131): 'b' is read here
}

const File = struct {
    n: i32,

    fn close(self: *File) void { self.n = 0; }
};
fn open(k: i32) !File { return if (k < 0) error.missing else .{ .n = k }; }

// 出错离开时，defer 里的还没有值
fn closes(k: i32) !i32 {
    var f: File = undefined;
    defer f.close(); // #error(S131): there's a way out before 'f' has been given a value
    f = try open(k);
    return f.n;
}

fn closes_on_error(k: i32) !i32 {
    var f: File = undefined;
    errdefer f.close(); // #error(S131): there's a way out before 'f'
    if (k == 9) return 0;
    f = try open(k);
    return f.n;
}

// ---------------------------------------------------------------- 下面的都不说

fn closes_if(k: i32) !i32 {
    var f: File = undefined;
    var on = false;
    defer if (on) f.close();
    f = try open(k);
    on = true;
    return f.n;
}

fn closes_after(k: i32) !i32 {
    var f: File = undefined;
    errdefer { if (k > 0) f.close(); }
    if (k == 9) return 0;
    f = try open(k);
    defer f.close();
    return f.n;
}

fn filled() i32 {
    var p: P = undefined;
    p.set(1);
    var q: P = undefined;
    q.y = 2;
    var v: #Vector(4, i32) = undefined;
    for i in [0..4) { v[i] = i as i32; }
    var bytes: [64]u8 = undefined;
    const s = bytes[0..8];
    return p.x + q.y + v[1] + s.len as i32 + bytes.len as i32;
}

fn every_way(k: i32) i32 {
    var n: i32 = undefined;
    switch (k) { 0 => n = 3, 1 => return 5, else => #panic("no") }
    var m: i32 = undefined;
    if (k == 2) m = 1;
    return n + m; // 也许有了
}

// 上一圈赋的
fn rising(xs: []const i32) bool {
    var last: i32 = undefined;
    for x, i in xs, [0..) {
        if (i != 0 and last > x) return false;
        last = x;
    }
    return true;
}

fn first_then(xs: []const i32) i32 {
    var best: i32 = undefined;
    var any = false;
    for x in xs {
        if (!any) { best = x; any = true; continue; }
        best = #max(best, x);
    }
    return if (any) best else 0;
}

fn again(xs: []const P) i32 {
    var got: P = undefined;
    var n: i32 = 0;
    for x, i in xs, [0..) {
        const last = got;
        got = x;
        if (i != 0) n += last.x;
    }
    return n;
}

fn later(a: mem.Allocator) i32 {
    var xs: []i32 = undefined;
    defer mem.free(a, xs);
    xs = mem.alloc(a, i32, 3);
    for *x in xs { x.* = 1; }
    return xs[0];
}

fn shell() P {
    var p: P = undefined; // 空壳交给调用的填
    return p;
}

fn quiet() void {
    var x: i32 = undefined;
    _ = x;
}

pub fn main() void {
    const a = mem.c_allocator();
    io.println($"{plain()}{parts()}{sum(&.{})}{count(1)}{found(1)}{copied()}{filled()}{every_way(0)}{rising(&.{})}{first_then(&.{})}{again(&.{})}{later(a)}");
    io.println($"{closes(1) catch 0}{closes_on_error(1) catch 0}{closes_if(1) catch 0}{closes_after(1) catch 0}");
    _ = shell();
    quiet();
}
