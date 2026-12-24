// 只读的方法（self: *const T）接在临时值后面：调用的结果、字面量，一串接着写；编译期也一样。
// 临时的值放进一个临时的位置、取它的地址（同 &f(x)）。要改 self 的方法在临时值上是错（sema/addr_of_call）
// #output: 13 5 13
// #output: 7
import std.io;

const Box = struct {
    w: i32,
    h: i32,

    fn moved(self: *const Box, d: i32) Box {
        return .{ .w = self.w + d, .h = self.h + d };
    }

    fn grown(self: *const Box, d: i32) Box {
        return .{ .w = self.w + d, .h = self.h };
    }
};

fn make(w: i32) Box {
    return .{ .w, .h = 1 };
}

const folded = comptime make(2).moved(1).grown(4).w;

pub fn main() void {
    const b = make(2);
    const a = b.moved(1).grown(10).w;
    const lit = (Box{ .w = 4, .h = 1 }).moved(1).w;
    const sum = make(2).moved(1).grown(10).w;
    io.println($"{a} {lit} {sum}");
    io.println($"{folded}");
}
