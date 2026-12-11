// 可选（syntax.md 第 9 节）：?T、null、orelse（含 orelse return / continue）、if 和 while 的捕获、.?、== null、可以为空的指针、?*T 比地址
// #output: find 7 = 2
// #output: find 9 = none
// #output: k = 0
// #output: sum = 10
// #output: first even = 4
// #output: ptr = 42 null
// #output: same true false true false
// #release
import std.core.io;

fn find(xs: []const i32, want: i32) ?usize {
    for (xs, 0..) |x, i| {
        if (x == want) return i;
    }
    return null;
}

const Counter = struct {
    n: u32,
    limit: u32,

    pub fn next(self: *Counter) ?u32 {
        if (self.n >= self.limit) return null;
        self.n += 1;
        return self.n;
    }
};

fn first_even(xs: []const i32) i32 {
    for (xs) |x| {
        const half = if (x % 2 == 0) x else continue;
        return half;
    }
    return -1;
}

fn index_or_zero(xs: []const i32, want: i32) usize {
    const at = find(xs, want) orelse return 0;
    return at;
}

fn show(p: ?*i32) void {
    if (p) |v| {
        io.print($"{v.*}");
    } else {
        io.print("null");
    }
}

pub fn main() void {
    const xs: [4]i32 = .{ 3, 5, 7, 4 };
    io.print("find 7 = ");
    if (find(&xs, 7)) |at| io.print($"{at}") else io.print("none");
    io.println("");
    io.print("find 9 = ");
    const nine = find(&xs, 9);
    if (nine == null) io.println("none");
    const k = find(&xs, 9) orelse 0;
    io.println($"k = {k}");
    var c = Counter{ .n = 0, .limit = 4 };
    var total: u32 = 0;
    while (c.next()) |v| total += v;
    io.println($"sum = {total}");
    io.println($"first even = {first_even(&xs)}");
    _ = index_or_zero(&xs, 1);
    var answer: i32 = 42;
    io.print("ptr = ");
    show(&answer);
    io.print(" ");
    show(null);
    io.println("");
    const some: ?u32 = 5;
    if (some.? != 5) io.println("wrong");
    var other: i32 = 1;
    const pa: ?*i32 = &answer;
    const none: ?*i32 = null;
    io.println($"same {pa == &answer} {pa == &other} {pa != none} {none == pa}"); // ?*T 和 *T、?*T 比地址
}
