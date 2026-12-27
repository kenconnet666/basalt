// &(x ?? return …)：x 是放得住的位置、右边离开时，指着 x 里面的值——改得到、出了这一句也还在；
// 右边是值的照旧是一份临时的（只读）
// #output: 7 7
// #output: none
// #output: 12
// #output: 3
// #output: 42
import std.io;

const Box = struct { n: i32 };

fn bump(slot: *?Box) bool {
    const b = &(slot.* ?? return false);
    b.n += 2;
    return true;
}

fn read(b: *const Box) i32 {
    return b.n;
}

pub fn main() void {
    var one: ?Box = .{ .n = 5 };
    _ = bump(&one);
    io.println($"{one.!.n} {(one ?? Box{ .n = 0 }).n}");
    var none: ?Box = null;
    if (!bump(&none)) io.println("none");
    var all = [_]?Box{ .{ .n = 1 }, null, .{ .n = 1 } };
    var kept: [3]*Box = undefined;
    var many: usize = 0;
    for i in [0..all.len) {
        kept[many] = &(all[i] ?? continue);
        many += 1;
    }
    for p, k in kept[0..many], [1 as i32..) { p.n = k * 6; }
    var at: usize = 0;
    const next: Fn() usize = || => { // 下标里有副作用的只算一次
        at += 1;
        return at;
    };
    const third = &(all[next() + 1] ?? {
        io.println("missing");
        return;
    });
    io.println($"{third.n}");
    io.println($"{at + many as usize}");
    io.println($"{read(&(none ?? Box{ .n = 42 }))}");
}
