// 地址逃逸（S031，safety.md 第 2 节）：里层 { } 的局部变量、&.{ … } 的临时值的地址存进外层的变量，出了那个块再读它就悬空
import std.core.mem;

const Holder = struct {
    p: ?*const u32 = null,
    ids: []const u32 = &.{},
    n: u32 = 0,
};

fn block_local(c: bool) u32 {
    var zero: u32 = 0;
    var p: *const u32 = &zero;
    if (c) {
        var inner: u32 = 7;
        inner += 1;
        p = &inner;
    }
    zero += 1;
    return p.*; // #error(S031): 'p' still points into 'inner', a variable of a block that has ended
}

// 有运行时的值的 &.{ … } 是它所在的块的栈上的临时数组（2026-12-23：调试适配器停在断点时报的编号这样丢过）
fn block_temp(n: u32) usize {
    var ids: []const u32 = &.{};
    switch (n) {
        0 => {},
        else => {
            ids = &.{ n, n + 1 };
        },
    }
    return ids.len; // #error(S031): 'ids' still points at a temporary of a block that has ended
}

// 存在字段里：读别的字段不报，整个交出去、读那个字段才报
fn block_field(n: u32) Holder {
    var h = Holder{};
    for k in [0..n) {
        var x: u32 = k;
        x += 1;
        h.p = &x;
        h.n += h.p.!.*; // 还在块里：好的
    }
    if (h.n == 0) return .{};
    return h; // #error(S031): 'h' still points into 'x'
}

fn block_field_read(n: u32) u32 {
    var h = Holder{};
    if (n != 0) {
        h.ids = &.{ n, n };
    }
    return h.ids[0]; // #error(S031): 'h' still points at a temporary
}

// 存在切片的元素里：循环里的闭包抓着这一轮的变量，出了循环再用那个切片就悬空（2026-12-26：引擎的碎裂这么崩过）
const Ram = struct { half: i32 = 0, at: Fn(i32) i32 };

fn run_all(rams: []const Ram) i32 {
    var sum: i32 = 0;
    for *r in rams { sum += r.at(10); }
    return sum;
}

fn block_element(a: mem.Allocator) i32 {
    const rams = mem.alloc(a, Ram, 3);
    defer mem.free(a, rams);
    for *r, q in rams, [0 as i32 ..) {
        r.* = .{ .half = q, .at = |t| => t * q };
    }
    return run_all(rams); // #error(S031): 'rams' still holds a lambda whose context was on the stack of a block that has ended
}

fn block_index(a: mem.Allocator) usize {
    const rams = mem.alloc(a, Ram, 3);
    for i in [0..rams.len) {
        const k = i as i32;
        rams[i].at = |t| => t + k;
        _ = rams[i].at(1); // 还在块里：好的
    }
    const n = rams.len; // 只看长度、放掉：好的
    mem.free(a, rams);
    return n;
}

// 不报的：块里用完；出了块先存了别的值；同一层的变量；常量的 &.{ … } 是只读数据
fn block_ok(n: u32) u32 {
    var a: u32 = n;
    var p: *const u32 = &a;
    var ids: []const u32 = &.{};
    var h = Holder{};
    while (a < 100) {
        var x: u32 = 1;
        x += n;
        p = &x;
        a += p.*;
        ids = &.{ 1, 2, 3 };
        h.ids = &.{ n, x };
        a += h.ids[1] + 100;
    }
    p = &a;
    h.ids = ids;
    return p.* + ids[0] + h.ids[0];
}

// 经悬空的指针、切片写，复合赋值（先读）：同读一样报；写别的字段不报
const Out = struct { buf: []u32 = &.{}, n: u32 = 0 };

fn block_write(c: bool) u32 {
    var zero: u32 = 0;
    var p: *u32 = &zero;
    if (c) {
        var inner: u32 = 7;
        inner += 1;
        p = &inner;
    }
    p.* = 3; // #error(S031): 'p' still points into 'inner'
    return zero;
}

fn block_write_slice(n: u32) u32 {
    var w = Out{};
    if (n != 0) {
        var tmp = [_]u32{ n, n };
        w.buf = tmp[0..2];
        w.n = w.buf[1];
    }
    w.n += 1;
    w.buf[0] = 1; // #error(S031): 'w' still points into 'tmp'
    return w.n;
}

fn block_compound(c: bool) u32 {
    var zero: u32 = 0;
    var p: *u32 = &zero;
    if (c) {
        var inner: u32 = 7;
        inner += 1;
        p = &inner;
    }
    p.* += 3; // #error(S031): 'p' still points into 'inner'
    return zero;
}

const Job = struct { run: ?Fn(i32) i32 = null };

fn call(j: Job) i32 {
    const f = j.run ?? return 0;
    return f(1);
}

// 不带花括号的一支：|f| 也是里层的，出了这一支闭包抓的 f 就没了
fn no_braces(add: ?i32) i32 {
    var j = Job{};
    if (add) |n| j.run = |x| => x + n;
    return call(j); // #error(S031): 'j' still holds a lambda
}

fn by_loop(xs: []const i32) i32 {
    var j = Job{};
    for x in xs { j.run = |y| => x + y; }
    return call(j); // #error(S031): 'j' still holds a lambda
}

fn by_break(xs: []const i32) i32 {
    var last: ?*const i32 = null;
    for x in xs {
        const twice = x * 2;
        if (twice > 4) {
            last = &twice;
            break; // 走到循环后面：last 指着的已经没了
        }
    }
    return (last ?? return 0).*; // #error(S031): 'last' still points into 'twice'
}

// 都对的：块里已经走掉了，后面的那句读到的不是它
fn left_already(xs: []const ?i32) i32 {
    var sum: i32 = 0;
    for x in xs {
        var j = Job{};
        if (x) |n| {
            j.run = |y| => y + n;
            sum += call(j);
            continue;
        }
        sum += call(j);
    }
    return sum;
}

fn returned(x: ?i32) i32 {
    var j = Job{};
    if (x) |n| {
        j.run = |y| => y + n;
        return call(j);
    }
    return call(j);
}

pub fn main() void {
    _ = block_write(true);
    _ = block_write_slice(1);
    _ = block_compound(true);
    _ = block_local(true);
    _ = block_temp(3);
    _ = block_field(2);
    _ = block_field_read(1);
    _ = block_ok(1);
    _ = no_braces(1);
    _ = by_loop(&.{1});
    _ = by_break(&.{3});
    _ = left_already(&.{1});
    _ = returned(1);
}
