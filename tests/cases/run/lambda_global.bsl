// 函数外面的 lambda：全局的初值、常量表里、字段的默认值、编译期的参数。没有东西可抓，是个普通的函数
// #output: 8 12 -3
// #output: 7 5
// #output: 42 9
// #output: 3 4
import std.io;

const twice: *const fn (i32) i32 = |x| => x * 2;
const triple: Fn(i32) i32 = |x| => x * 3;

const Op = struct { name: []const u8, run: *const fn (i32, i32) i32 };
const ops = [_]Op{
    .{ .name = "add", .run = |a, b| => a + b },
    .{ .name = "sub", .run = |a, b| => a - b },
};

const Button = struct {
    width: *const fn () i32 = || => 42,
    on_click: ?Fn(i32) i32 = null,
};

fn Column(comptime f: *const fn () i32) type {
    return struct {
        pub fn value() i32 {
            return f();
        }
    };
}

const Nine = Column(|| => {
    var n: i32 = 0;
    for i in [0..4) { n += i as i32; }
    return n + 3;
});

var chosen: *const fn (i32) i32 = |x| => x + 1;

pub fn main() void {
    io.println($"{twice(4)} {triple(4)} {ops[1].run(2, 5)}");
    io.println($"{ops[0].run(2, 5)} {ops[1].run(9, 4)}");
    const b = Button{};
    io.println($"{b.width()} {Nine.value()}");
    const before = chosen(2);
    chosen = |x| => x + 2;
    io.println($"{before} {chosen(2)}");
}
