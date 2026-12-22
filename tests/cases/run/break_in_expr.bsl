// break 写在表达式里（x ?? break）时照样算跳出循环：while (true) 后面的语句走得到，漏写 return 照样报
// #output: 10 2 14 7 3
import std.io;

const It = struct {
    n: i32,

    fn next(self: *It) ?i32 {
        if (self.n == 0) return null;
        self.n -= 1;
        return self.n;
    }
};

fn compound(it: *It) i32 {
    var s: i32 = 0;
    while (true) { s += (it.next() ?? break); }
    return s;
}

fn condition(it: *It) i32 {
    var s: i32 = 0;
    while (true) {
        if ((it.next() ?? break) > 2) s += 1;
    }
    return s;
}

fn subject(it: *It) i32 {
    var s: i32 = 0;
    while (true) {
        switch (it.next() ?? break) {
            1 => s += 10,
            else => s += 1,
        }
    }
    return s;
}

fn target(it: *It, xs: []i32) i32 {
    while (true) { xs[(it.next() ?? break) as usize] = 7; }
    return xs[0];
}

// 里面那层循环的条件里跳出外面那层
fn outer_break(it: *It) i32 {
    var s: i32 = 0;
    outer: while (true) {
        while ((it.next() ?? break :outer) > 100) {}
        s += 1;
    }
    return s;
}

pub fn main() void {
    var its = [_]It{ .{ .n = 5 }, .{ .n = 5 }, .{ .n = 5 }, .{ .n = 2 }, .{ .n = 3 } };
    var xs = [_]i32{ 0, 0, 0 };
    io.println($"{compound(&its[0])} {condition(&its[1])} {subject(&its[2])} {target(&its[3], &xs)} {outer_break(&its[4])}");
}
