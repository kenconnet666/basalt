// .名字(…) 落到期望的类型里的泛型函数（2027-01-01）：类型靠实参推、编译期的参数也行；?T、!T、字段、返回值都一样
import std.io;

const Box = struct {
    n: usize,

    pub fn init(x: $T) Box { _ = x; return .{ .n = #size_of(T) }; }
    pub fn fixed(comptime k: usize) Box { return .{ .n = k }; }
    pub fn checked(x: $T) !Box { return if (x == 0) error.empty else .{ .n = x as usize }; }
};

const Pair = struct { one: Box, two: ?Box = null };

fn make(big: bool) Box { return if (big) .init(1 as u64) else .init(1 as u8); }

pub fn main() !void {
    const a: Box = .init(3 as u32);
    const p = Pair{ .one = .fixed(7), .two = .init(.{ 1 as u32, 2 as u64 }) };
    const c: Box = try .checked(5 as i32);
    io.println($"{a.n} {p.one.n} {p.two.!.n} {c.n} {make(true).n} {make(false).n}"); // #output: 4 7 16 5 8 1
}
