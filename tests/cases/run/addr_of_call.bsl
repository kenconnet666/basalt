// &f(x)：算出来的值放进一个临时值再取地址，给要 *const T 的参数用；活到所在的块结束
// #output: 306
// #output: 912
// #output: 7
// #output: 15 9
// #output: 6
import std.io;

const Point = struct {
    x: i32,
    y: i32 = 0,

    fn sum(self: *const Point) i32 {
        return self.x + self.y;
    }
};

fn point(x: i32) Point {
    return .{ .x, .y = x * 2 };
}

fn maybe(x: i32) ?Point {
    return if (x < 0) null else point(x);
}

fn checked(x: i32) !Point {
    if (x < 0) return error.negative;
    return point(x);
}

fn total(p: *const Point, q: *const Point) i32 {
    return p.sum() * 100 + q.sum();
}

fn first(xs: *const [3]i32) i32 {
    return xs[0];
}

fn three(n: i32) [3]i32 {
    return .{ n, n + 1, n + 2 };
}

fn run() !void {
    io.println($"{total(&point(1), &point(2))}"); // 306
    io.println($"{total(&try checked(3), &(maybe(-1) ?? point(4)))}"); // 912
    io.println($"{first(&three(7))}"); // 7
    const p = &point(5); // 变量指着它，所在的块里一直有效
    var sum: i32 = 0;
    for i in [0..3) {
        const q = &point(i as i32); // 每一圈是新的
        sum += q.sum();
    }
    io.println($"{p.sum()} {sum}"); // 15 9
    const pick: ?*const Point = if (sum > 5) &point(6) else null;
    io.println($"{pick.!.x}"); // 6
}

pub fn main() void {
    run() catch |e| io.println($"{#error_name(e)}");
}
