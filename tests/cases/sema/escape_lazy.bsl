// 惰性的序列里留着 lambda：返回它，lambda 用的变量就没了（写记账程序撞到的，以前编得过、跑起来是野指针）
import std.core.mem;
import std.core.seq;
import std.io;

const Order = struct { who: []const u8, items: []const i32 };

fn over(xs: []const i32, k: i32) bool {
    const more = || => seq.items(xs).map(|x| => x + k); // #error(S031): this keeps a lambda that uses variables of this function
    return more().any(|x| => x > 3);
}

fn one(xs: []const i32, k: i32) seq.Seq(seq.Map(seq.SliceIter(i32), i32)) {
    const s = seq.items(xs).map(|x| => x + k);
    return s; // #error(S031): finish it here (collect, sum, …), write a loop, or keep the values with '#fn_box'
}

fn fine(a: mem.Allocator, xs: []const i32, k: i32) i32 {
    var all = seq.items(xs).map(|x| => x + k).collect(a); // 当场跑完的不管
    defer all.deinit(a);
    const plain = || => seq.items(xs).map(|x| => x + 1).sum(); // 没抓外面的
    return all.items[0] + plain();
}

pub fn main() void {
    const a = mem.c_allocator();
    const all = [_]Order{ .{ .who = "a", .items = &.{ 1, 2 } } };
    var lines = seq.items(&all).flat_map(|o| => seq.items(o.items).map(|x| => .{ o.who, x })).collect(a); // #error(S031): this keeps a lambda
    defer lines.deinit(a);
    var s = one(&.{1}, 2);
    io.println($"{over(&.{ 1, 2 }, 2)} {s.sum()} {fine(a, &.{1}, 2)}");
}
