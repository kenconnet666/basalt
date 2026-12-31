// return if / return switch 里有一支是 { … }：做完它就返回（2026-12-31 以前接着往下跑）；普通函数、带插值参数的、lambda 都一样
// #output: one 204
// #output: ok
// #output: one 7
// #output: seven
// #output: ok
// #output: one 500
// #output: refused
// #output: one 9
// #output: nine
// #output: ok
// #output: two!
// #output: refused
// #output: past
// #output: three 2
// #output: three past
// #output: 1 2 big
// #output: odd
// #output: 6
import std.core.fmt;
import std.io;

fn one(n: u32, s: fmt.Interp) !void { // 收插值的：展开在调用处
    io.println(s);
    if (n != 9) {
        return switch (n) {
            in [200..299] => {},
            7 => { io.println($"seven"); return; },
            else => error.refused,
        };
    }
    io.println($"nine");
}

fn two(n: u32) !void {
    if (n < 5) return if (n == 1) {} else if (n == 2) { io.println($"two!"); } else error.refused;
    io.println($"past");
}

fn three(n: u32) void {
    if (n < 5) return switch (n) { 1 => {}, 2 => io.println($"three 2"), else => return };
    io.println($"three past");
}

fn four(n: u32) !u32 { // 要值的：{ … } 自己得返回出去
    if (n < 9) return switch (n) { 1 => { return 1; }, 2 => 2, else => error.big };
    return 0;
}

fn say(r: !void) void {
    if (r) |_| io.println($"ok") else |e| io.println($"{e}");
}

pub fn main() !void {
    for n in [_]u32{ 204, 7, 500, 9 } { say(one(n, $"one {n}")); }
    try two(1);
    try two(2);
    if (two(3)) |_| {} else |e| io.println($"{e}");
    try two(8);
    for n in [_]u32{ 1, 2, 3, 6 } { three(n); }
    const big = if (four(3)) |_| "?" else |e| #error_name(e);
    io.println($"{try four(1)} {try four(2)} {big}");
    const g = |n: u32| => switch (n) { 1 => {}, else => error.odd };
    try g(1);
    if (g(3)) |_| {} else |e| io.println($"{e}");
    var hits: u32 = 0;
    const h = |n: u32| => if (n > 3) { hits += n; } else { hits += 1; };
    h(5);
    h(1);
    io.println($"{hits}");
}
