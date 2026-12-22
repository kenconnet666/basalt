// 给类型的内建函数上接着取成员：#TypeOf(x).常量 / 函数 / 类型里的类型，#elem(T).…
// #output: 4 7 3 9
import std.io;

fn Box(T: type) type {
    return struct {
        v: T,
        pub const Item = T;
        pub const width = #size_of(T);
        pub fn make(v: T) Box(T) {
            return .{ .v = v };
        }
    };
}

pub fn main() void {
    const b = Box(i32){ .v = 1 };
    const c = #TypeOf(b).make(7);
    const n: #TypeOf(b).Item = 3;
    const list = [_]Box(i32){b};
    io.println($"{#TypeOf(b).width} {c.v} {n} {#elem(#TypeOf(list)).make(9).v}");
}
