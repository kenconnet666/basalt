// 编译期求值（syntax.md 第 16 节）：comptime f(…) 在编译时跑，C 里是算好的常量；全局常量互相算、数组的长度用常量；
// 编译期里的循环、defer、switch、错误联合、可选、结构体、方法、泛型函数、递归
// #output: table: 0 1996959894 3993919788 2567524794
// #output: sizes: 8 16 4
// #output: fib: 6765 55
// #output: point: 5 6 many
// #output: parse: 42 bad none 7
// #output: words: 3 sorted 1 2 5 9
// #output: flow: 10 tail ran 2
// #output: chosen: true 0 4 true
import builtin;
import std.core.io;

// 编译期 if 选类型（同 Zig）：条件编译期就知道，只看选中的那支（另一支可以是别的平台才有的类型）；
// 没开 --profile 时 Slot 是空的结构体，放在别的结构体里不占地方
const Word = if (#size_of(usize) == 8) u64 else u32;
const Slot = if (builtin.profile) ProfiledSlot else EmptySlot;
const Small = if (false) u64 else if (true) u32 else u8;
const ProfiledSlot = struct {
    ctx: ?*anyopaque = null,
};
const EmptySlot = struct {};
const Guarded = struct {
    n: u32 = 0,
    slot: Slot = .{},
};

const n: usize = 4;
const m: usize = n * 2;
const k: u32 = (m + 8) as u32;

// CRC32 的表（前 4 项）
fn make_table() [4]u32 {
    var t: [4]u32 = undefined;
    for (0..4) |i| {
        var c: u32 = i as u32;
        for (0..8) |_| {
            c = if (c & 1 != 0) 0xedb88320 ^ (c >> 1) else c >> 1;
        }
        t[i] = c;
    }
    return t;
}

const table = comptime make_table();

fn fib(x: u32) u64 {
    if (x < 2) return x;
    return fib(x - 1) + fib(x - 2);
}

const Point = struct {
    x: i32,
    y: i32,

    fn scaled(self: Point, f: i32) Point {
        return .{ .x = self.x * f, .y = self.y * f };
    }
};

fn mid(p: Point) Point {
    return .{ .x = p.x / 2, .y = p.y * 3 };
}

fn name_of(x: u32) []const u8 {
    return switch (x) {
        1 => "one",
        2, 3 => "few",
        else => "many",
    };
}

const ParseError = error{bad};

fn parse(s: []const u8) ParseError!u32 {
    var v: u32 = 0;
    for (s) |ch| {
        if (ch < '0' or ch > '9') return error.bad;
        v = v * 10 + (ch - '0');
    }
    return v;
}

fn first_even(xs: []const u32) ?u32 {
    for (xs) |x| {
        if (x % 2 == 0) return x;
    }
    return null;
}

fn biggest(a: $T, b: T) T {
    return if (a > b) a else b;
}

fn count_words(s: []const u8) u32 {
    var words: u32 = 0;
    var inside = false;
    for (s) |ch| {
        if (ch == ' ') {
            inside = false;
            continue;
        }
        if (!inside) words += 1;
        inside = true;
    }
    return words;
}

fn sorted() [4]u32 {
    var a = [_]u32{ 9, 2, 5, 1 };
    var i: usize = 1;
    while (i < a.len) : (i += 1) {
        var j = i;
        while (j > 0 and a[j - 1] > a[j]) : (j -= 1) {
            const t = a[j];
            a[j] = a[j - 1];
            a[j - 1] = t;
        }
    }
    return a;
}

const odds = [_]u32{ 1, 3 };

var tail_ran: u32 = 0;

fn with_defer() u32 {
    var x: u32 = 1;
    {
        defer x *= 10;
        x += 0;
    }
    return x;
}

fn steps() u32 {
    var i: u32 = 0;
    while (true) {
        i += 1;
        if (i == 2) break;
    }
    return i;
}

pub fn main() void {
    var buf: [m]u8 = undefined;
    buf[0] = 1;
    var wide: [k]u8 = undefined;
    wide[0] = 2;
    io.println($"table: {table[0]} {table[1]} {table[2]} {table[3]}");
    io.println($"sizes: {buf.len} {wide.len} {n}");
    const big = comptime fib(20);
    io.println($"fib: {big} {comptime fib(10)}");
    const p = comptime mid(Point{ .x = 10, .y = 2 });
    const s = comptime name_of(7);
    io.println($"point: {p.x} {p.y} {s}");
    const ok = comptime parse("42");
    const bad = comptime parse("4x");
    const none = comptime first_even(&odds);
    const q = comptime Point.scaled(.{ .x = 1, .y = 2 }, 3);
    io.print("parse: ");
    if (ok) |v| io.print($"{v} ") else |_| io.print("? ");
    if (bad) |_| io.print("? ") else |e| io.print($"{e} ");
    if (none) |_| io.print("? ") else io.print("none ");
    io.println($"{biggest(q.x, comptime biggest(5 as i32, 7))}");
    const words = comptime count_words("  a bc  d ");
    const order = comptime sorted();
    io.println($"words: {words} sorted {order[0]} {order[1]} {order[2]} {order[3]}");
    io.println($"flow: {comptime with_defer()} tail ran {comptime steps()}");
    tail_ran += 1;
    const g: Guarded = .{};
    io.println($"chosen: {#size_of(Word) == #size_of(usize)} {#size_of(Slot)} {#size_of(Small)} {#size_of(Guarded) == #size_of(u32) and g.n == 0}"); // Word 按指针宽度挑
}
