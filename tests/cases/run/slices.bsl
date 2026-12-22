// 切片和数组：for 遍历切片（带下标）、数组切成切片、下标读写、0.. 的区间；&.{ … } 当 ?[]const T、![]const T（照里面的切片做）
// #output: sum = 10
// #output: middle = 5
// #output: 0:9 1:2 2:3 3:4
// #output: count = 3
// #output: opt 6 none, err 9
// #output: last 7 8
import std.io;

const Bag = struct {
    xs: [3]i32 = .{ 1, 2, 3 },

    fn all(self: *Bag) []i32 {
        return self.xs[0..];
    }
};

fn bump(p: *i32) void {
    p.* += 1;
}

fn sum(xs: []const i32) i64 {
    var total: i64 = 0;
    for x in xs {
        total += x;
    }
    return total;
}

fn count_over(xs: []const i32, limit: i32) usize {
    var n: usize = 0;
    for i in [0..xs.len) {
        if (xs[i] > limit) n += 1;
    }
    return n;
}

const Opts = struct {
    weights: ?[]const i32 = null,
};

fn defaults(fail: bool) ![]const i32 {
    if (fail) return error.nope;
    return &.{ 4, 5 };
}

pub fn main() void {
    var a: [4]i32 = .{ 1, 2, 3, 4 };
    io.println($"sum = {sum(&a)}");
    io.println($"middle = {sum(a[1..3])}");
    a[0] = 9;
    const s: []i32 = a[0..];
    for x, i in s, [0..) {
        if (i > 0) io.print(" ");
        io.print($"{i}:{x}");
    }
    io.println("");
    io.println($"count = {count_over(s, 2)}");
    const o = Opts{ .weights = &.{ 1, 2, 3 } };
    const none = Opts{};
    const d = defaults(false) catch &.{};
    io.println($"opt {sum(o.weights.!)} {if (none.weights == null) "none" else "some"}, err {sum(d)}");
    var bag = Bag{}; // 调用得到的切片从末尾数：能赋值、能取地址
    bag.all()[^1] = 7;
    const was = bag.xs[2];
    bump(&bag.all()[^1]);
    io.println($"last {was} {bag.all()[^1]}");
}
