// lambda 的体是一句赋值（同 switch 的一支）：当实参、当字段的值、+= 这些；后面照样接别的字段、别的实参
// #output: 3 list 7
// #output: 5 9
// #output: 2 1
import std.io;

const Page = enum { home, list };
const State = struct { n: i32 = 0, page: Page = .home, last: i32 = 0 };
const Hooks = struct { on_click: Fn(*State) void, on_move: Fn(*State, i32) void, name: []const u8 = "" };

fn twice(f: Fn(i32) void, more: i32) void {
    f(more);
    f(more + 1);
}

pub fn main() void {
    var s = State{};
    const hooks = Hooks{ .on_click = |s| => s.page = .list, .on_move = |s, x| => s.n += x, .name = "h" };
    hooks.on_click(&s);
    hooks.on_move(&s, 3);
    twice(|x| => s.last = x, 6);
    io.println($"{s.n} {s.page} {s.last}");
    var a: [2]i32 = .{ 0, 0 };
    const put: Fn(i32, i32) void = |i, x| => a[i as usize] = x;
    put(0, 5);
    put(1, 9);
    io.println($"{a[0]} {a[1]}");
    var left: i32 = 1;
    var right: i32 = 2;
    const swap: Fn() void = || => .{ left, right } = .{ right, left };
    swap();
    io.println($"{left} {right}");
}
