// 回调参数个数由竖线内的声明决定。箭头也能区分分支里的回调和 switch 的捕获。
// #output: 2 3 9 9 4
import std.io;

const Item = struct { xx: u32 };

fn apply(n: Item, body: Fn(Item) u32) u32 {
    return body(n);
}

pub fn main() void {
    const data = [_]Item{ .{ .xx = 4 }, .{ .xx = 5 } };
    const zero: Fn() u32 = || => 2;
    const ignore: Fn(u32) u32 = |_| => 3;
    const inc: Fn(u32) u32 = |n| => { return n + 1; };
    var sum: u32 = 0;
    for n in data {
        sum += apply(n, |v| => v.xx);
    }
    const flag = sum == 9;
    const selected: Fn(u32) u32 = switch (flag) {
        true => |n| => n + 2,
        false => |n| => n * 2,
    };
    var mask: u32 = 0;
    mask |= 2;
    io.println($"{zero()} {ignore(9)} {inc(8)} {sum} {selected(mask)}");
}
