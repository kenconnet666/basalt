// 查询当值（syntax.md 第 14.1 节）：没有 into 的查询是惰性的序列（有栈的生成器 co.Generator(T)）——能从函数返回、先存着、接 for；
// 用到的外层变量按值拷进去（造好以后外层改了不影响它）；next() 时才跑（一次跑到下一个 select）；用完 deinit（接 for 的由循环放）
// #output: adults ann cid
// #output: scaled 10 20 30 | k later 99
// #output: lazy 0 then 1 then 2
// #output: pairs (1,a) (1,b) (2,a) (2,b)
// #output: nested 4 16 36
import std.io;
import std.core.co;

const User = struct { name: []const u8, age: u32 };

fn adults(users: []const User) co.Generator([]const u8) {
    return from u in users where u.age >= 18 select u.name;
}

var calls: u32 = 0;

fn bump(x: u32) u32 {
    calls += 1;
    return x;
}

const Pair = struct { n: u32, c: []const u8 };

// 生成器里再用查询当值：外层（生成器的体）的变量也按值拷进去
fn squares_of_evens(y: *co.Yielder(u32), limit: u32) !void {
    const xs = [_]u32{ 1, 2, 3, 4, 5, 6 };
    for v in (from x in xs where x % 2 == 0 and x <= limit select x * x) { try y.put(v); }
}

pub fn main() void {
    const users = [_]User{ .{ .name = "ann", .age = 30 }, .{ .name = "bob", .age = 12 }, .{ .name = "cid", .age = 18 } };
    io.print("adults");
    for n in adults(users[0..]) { io.print($" {n}"); }
    io.println("");

    const xs = [_]u32{ 1, 2, 3 };
    var k: u32 = 10;
    var g = from x in xs select x * k;
    k = 99;
    io.print("scaled");
    while (g.next()) |v| io.print($" {v}");
    io.println($" | k later {k}");

    var lz = from x in xs select bump(x);
    io.print($"lazy {calls}");
    _ = lz.next();
    io.print($" then {calls}");
    _ = lz.next();
    io.println($" then {calls}");

    const letters = [_][]const u8{ "a", "b" };
    io.print("pairs");
    for p in (from n in [1..3) from c in letters select Pair{ .n = n as u32, .c }) { io.print($" ({p.n},{p.c})"); }
    io.println("");

    io.print("nested");
    for v in co.generator(u32, .{}, squares_of_evens, .{6 as u32}) { io.print($" {v}"); }
    io.println("");
    lz.deinit();
    g.deinit();
}
// #not: wasm32（wasm 不能切栈（有栈协程）；放在最后：上面的行号不变）
