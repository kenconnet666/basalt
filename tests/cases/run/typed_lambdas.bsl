// 参数的类型都写了的 lambda 不用外面给函数类型（syntax.md 第 13 节）：结果的类型从体来；交给 f: $F 的也行，拿 #return_type(F)。
// 值是类型时也能取它的声明、调它的函数：f.type.tag、f.type.make(…)（for f in #fields(T)）
// #output: add: 6 11
// #output: swap: b 1
// #output: chain: 9
// #output: block: 7 2
// #output: tags: 57 57 made: 4 names: 1 0
import std.io;

fn call_with(f: $F, x: i32) #return_type(F) {
    return f(x, "abc");
}

fn swapped(f: $F) #return_type(F) {
    return f(1, "b");
}

const A = struct {
    x: i32 = 0,
    pub const tag: u32 = 5;
    pub const names: []const []const u8 = &.{"p"};

    pub fn make(n: i32) A {
        return .{ .x = n };
    }
};

const B = struct {
    y: i32 = 0,
    pub const tag: u32 = 7;
    pub const names: []const []const u8 = &.{};

    pub fn make(n: i32) B {
        return .{ .y = n * 2 };
    }
};

fn tags(T: type) u32 {
    var n: u32 = 0;
    for f in #fields(T) { n = n * 10 + f.type.tag; }
    return n;
}

pub fn main() void {
    const k: i32 = 3;
    const add = |x: i32, y: []const u8| => x + y.len as i32 + k; // 抓外层的 k
    io.println($"add: {add(1, "ab")} {call_with(|x: i32, y: []const u8| => x * 4 + y.len as i32, 2)}");
    const pair = swapped(|n: i32, s: []const u8| => .{ .s, .n });
    io.println($"swap: {pair.s} {pair.n}");
    const twice = |x: i32| => x * 2;
    const kept: Fn(i32) i32 = twice;
    io.println($"chain: {kept(k) + k}");

    var sum: i32 = 0;
    var times: i32 = 0;
    const note = |x: i32| => { // 语句体：结果是 void，能改外面的变量
        sum += x;
        times += 1;
    };
    note(3);
    note(4);
    io.println($"block: {sum} {times}");

    const Both = struct { a: A, b: B };
    const folded = comptime tags(Both);
    var both = Both{ .a = .{}, .b = .{} };
    for f in #fields(Both) { #field(both, f.name) = f.type.make(1); }
    io.print($"tags: {folded} {tags(Both)} made: {both.a.x + both.b.y + 1} names:");
    for f in #fields(Both) { io.print($" {f.type.names.len}"); }
    io.println("");
}
