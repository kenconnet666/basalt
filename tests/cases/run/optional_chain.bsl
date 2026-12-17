// 可选的其余写法（syntax.md 第 9 节）：?. 链（两层、末尾本来就是可选的不再包、末尾是 void 的调用）、放在内存里的 ?T（结构体、切片）、
// 可选的参数和返回值、全局常量、|*v| 改值、if 当值带捕获、orelse 右边也是可选的、while 捕获加继续表达式
// #output: city Paris unknown unknown
// #output: zip 75 none
// #output: flushed 1
// #output: name bob none
// #output: bumped 8
// #output: pick 3 9
// #output: steps 1 3 5 sum 9
// #output: limit 10 0
// #release
import std.io;

const Address = struct { city: []const u8, zip: ?u32 };
const User = struct { address: ?*Address };
const Writer = struct {
    count: u32,
    pub fn flush(self: *Writer) void { self.count += 1; }
};
const Pair = struct { a: i32, b: i32 };

const limit: ?u32 = 10;
const no_limit: ?u32 = null;

fn city_of(u: ?*User) []const u8 {
    return u?.address?.city orelse "unknown";
}

fn name_of(names: []const []const u8, i: usize) ?[]const u8 {
    if (i < names.len) return names[i];
    return null;
}

fn pair_or(p: ?Pair, other: ?Pair) ?Pair {
    return p orelse other;
}

fn half(x: u32) ?u32 { return if (x % 2 == 0) x / 2 else null; }

fn count_up(n: *u32, max: u32) ?u32 {
    if (n.* >= max) return null;
    n.* += 1;
    return n.*;
}

pub fn main() void {
    var paris = Address{ .city = "Paris", .zip = 75 };
    var nowhere = Address{ .city = "?", .zip = null };
    var u1 = User{ .address = &paris };
    var u2 = User{ .address = null };
    io.println($"city {city_of(&u1)} {city_of(&u2)} {city_of(null)}");
    const z1 = u1.address?.zip orelse 0;
    const u3 = User{ .address = &nowhere };
    io.print($"zip {z1} ");
    if (u3.address?.zip == null) io.println("none");
    var w = Writer{ .count = 0 };
    var maybe_w: ?*Writer = &w;
    maybe_w?.flush();
    maybe_w = null;
    maybe_w?.flush();
    io.println($"flushed {w.count}");
    const names: [1][]const u8 = .{"bob"};
    io.print($"name {name_of(&names, 0) orelse "?"} ");
    if (name_of(&names, 3)) |n| io.println(n) else io.println("none");
    var slot: ?i32 = 7;
    if (slot) |*v| v.* += 1;
    io.println($"bumped {slot.!}");
    const p = pair_or(null, Pair{ .a = 3, .b = 4 }).!;
    const q = if (pair_or(Pair{ .a = 9, .b = 0 }, null)) |got| got.a else -1;
    io.println($"pick {p.a} {q}");
    var n: u32 = 0;
    var sum: u32 = 0;
    io.print("steps");
    while (count_up(&n, 6)) |k| : (n += 1) {
        io.print($" {k}");
        sum += k;
    }
    io.println($" sum {sum}");
    io.println($"limit {limit.!} {no_limit orelse 0}");
    if (half(3) != null or half(4).! != 2) io.println("wrong");
}
