// 查询当值（syntax.md 第 14.1 节）：没有 into 的查询是惰性的序列（co.Gen(T)）——能从函数返回、先存着、接 for；
// 用到的外层变量按值拷进去（造好以后外层改了不影响它）；next() 时才跑（一次跑到下一个 select）
// #output: adults ann cid
// #output: scaled 10 20 30 | k later 99
// #output: lazy 0 then 1 then 2
// #output: pairs (1,a) (1,b) (2,a) (2,b)
// #output: nested 4 16 36
import std.core.io;
import std.core.co;

const User = struct { name: []const u8, age: u32 };

fn adults(users: []const User) co.Gen([]const u8) {
    return from u in users where u.age >= 18 select u.name;
}

var calls: u32 = 0;

fn bump(x: u32) u32 {
    calls += 1;
    return x;
}

const Pair = struct { n: u32, c: []const u8 };

// 生成器里再用查询当值：外层（生成器）的变量也按值拷进去
async fn squares_of_evens(limit: u32) co.Gen(u32) {
    const xs = [_]u32{ 1, 2, 3, 4, 5, 6 };
    const seq = from x in xs where x % 2 == 0 and x <= limit select x * x;
    var it = seq;
    defer it.deinit();
    while (it.next()) |v| yield v;
}

pub fn main() void {
    const users = [_]User{ .{ .name = "ann", .age = 30 }, .{ .name = "bob", .age = 12 }, .{ .name = "cid", .age = 18 } };
    io.print("adults");
    for (adults(users[0..])) |n| io.print($" {n}");
    io.println("");

    const xs = [_]u32{ 1, 2, 3 };
    var k: u32 = 10;
    var g = from x in xs select x * k;
    defer g.deinit();
    k = 99;
    io.print("scaled");
    while (g.next()) |v| io.print($" {v}");
    io.println($" | k later {k}");

    var lz = from x in xs select bump(x);
    defer lz.deinit();
    io.print($"lazy {calls}");
    _ = lz.next();
    io.print($" then {calls}");
    _ = lz.next();
    io.println($" then {calls}");

    const letters = [_][]const u8{ "a", "b" };
    io.print("pairs");
    for (from n in 1..3 from c in letters select Pair{ .n = n as u32, .c = c }) |p| io.print($" ({p.n},{p.c})");
    io.println("");

    io.print("nested");
    for (squares_of_evens(6)) |v| io.print($" {v}");
    io.println("");
}
