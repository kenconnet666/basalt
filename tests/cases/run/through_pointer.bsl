// 经一层指针取成员、调方法：指着切片、数的和指着结构体的一样，不用先写 .*
// #output: 3 5 | ann | carol bob ann | bob carol
// #output: 9 0 | 2 1 3
import std.core.collections.{List};
import std.core.mem;
import std.io;

fn grown(xs: *[]u8) usize {
    xs.* = xs.*[0..#min(xs.len, 2)];
    xs.sort();
    return xs.len;
}

pub fn main() void {
    var names = [_][]const u8{ "ann", "carol", "bob" };
    var most: usize = 0;
    var short: []const u8 = "";
    for *n in &names {
        most = #max(most, n.len);
        if (n.starts_with("a")) short = n.trim();
    }
    io.print($"{names.len} {most} | {short} | ");
    names[0..].sort_by(|x, y| => x.len > y.len or x.len == y.len and y.compare(x.*) < 0); // 长的在前
    io.print($"{names[0..].join(mem.c_allocator(), " ")} | ");
    var left = List([]const u8).init(mem.c_allocator());
    defer left.deinit();
    for *n in &names { if (!n.contains("nn")) left.push(n.*); }
    left.items.sort();
    io.println($"{left.items.join(mem.c_allocator(), " ")}");
    var x: i32 = -9;
    const p = &x;
    var bytes = [_]u8{ 2, 1, 3 };
    var some: []u8 = &bytes;
    const n = grown(&some);
    io.println($"{p.clamp(-20, 20) * -1} {p.clamp(0, 5)} | {n} {some[0]} {bytes[2]}");
}
