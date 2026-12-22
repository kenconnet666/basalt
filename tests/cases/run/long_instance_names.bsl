// 实参写出来很长的泛型实例：符号名截短、后面接内容的哈希。只差结尾的两份是两个实例，方法、类型函数造的类型、lambda 都不串
// #output: 1 2
// #output: 301 302
// #output: 13 23
import std.io;

const Item = struct { name: []const u8, value: i32 };

fn table(comptime last: i32) [40]Item {
    var xs: [40]Item = undefined;
    for i in [0..40) { xs[i] = .{ .name = "a rather long name that fills up the symbol", .value = i as i32 }; }
    xs[39].value = last;
    return xs;
}

fn Table(comptime items: [40]Item) type {
    return struct {
        pub const Row = struct { at: i32 };
        base: i32,

        pub fn last(self: Self) i32 {
            return self.base + items[39].value;
        }

        pub fn row(self: Self) Row {
            return .{ .at = self.last() + 10 };
        }
    };
}

fn last_of(comptime items: [40]Item, f: Fn(i32) i32) i32 {
    return f(items[39].value);
}

const one = comptime table(1);
const two = comptime table(2);

pub fn main() void {
    const a = Table(one){ .base = 0 };
    const b = Table(two){ .base = 0 };
    io.println($"{a.last()} {b.last()}");
    const k = 300;
    io.println($"{last_of(one, |x| => x + k)} {last_of(two, |x| => x + k)}");
    const c = Table(two){ .base = 11 };
    io.println($"{(Table(one){ .base = 2 }).row().at} {c.row().at}");
}
