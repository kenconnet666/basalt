// 元组直接比先后（2027-01-01）：先比前面的，一样才看后面；可空的没有值在前，文字按字典序；两边各只算一次
import std.io;
import std.core.time.{Date};

var calls: u32 = 0;

fn counted(x: i32) i32 {
    calls += 1;
    return x;
}

const Load = struct { total: u32, last: ?Date, name: []const u8 };

// 挑最合适的一个：次数少的、最久没轮到的、名字在前的
fn best(all: []const Load) []const u8 {
    var at: usize = 0;
    for l, i in all, [0..) {
        const b = all[at];
        if (.{ l.total, l.last, l.name } < .{ b.total, b.last, b.name }) at = i;
    }
    return all[at].name;
}

const earlier = .{ 1 as u8, 2 as i32 } < .{ 1 as u8, 3 as i32 }; // 编译期也行

pub fn main() void {
    const p = .{ 1 as u32, -2 as i8 };
    const q = .{ 1 as u32, 3 as i8 };
    io.println($"{p < q} {p <= q} {p > q} {p >= q} {p <= p} {p >= p} {p < p}"); // #output: true true false false true true false
    io.println($"{.{ 1.5 as f64, .{ 2 as u8, "a" } } < .{ 1.5 as f64, .{ 2 as u8, "ab" } }} {earlier}"); // #output: true true
    const day = Date.of(2027, 1, 1);
    io.println(best(&.{ // #output: wu
        .{ .total = 2, .last = null, .name = "chen" }, .{ .total = 1, .last = day, .name = "li" },
        .{ .total = 1, .last = null, .name = "zhao" }, .{ .total = 1, .last = null, .name = "wu" }
    }));
    const r = .{ counted(1), counted(2) } >= .{ counted(1), counted(3) };
    io.println($"{r} {calls}"); // #output: false 4
}
