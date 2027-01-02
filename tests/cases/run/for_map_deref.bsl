// 指着一张表的指针：写全了的 for k, v in m.* 和 for k, v in m 一样（2027-01-01 以前只认后一种）
// #output: 2 3
// #output: 2 5
// #output: a 1
// #output: 10
import std.core.collections.{ArrayHashMap, HashMap};
import std.heap;
import std.io;

const Value = union(enum) { table: HashMap(u32, u32), n: u32 };

fn total(m: *const ArrayHashMap([]const u8, u32)) u32 {
    var n: u32 = 0;
    for k, v, i in m.*, [1 as u32 ..) { io.println($"{k} {v}"); n += v * i; }
    return n;
}

pub fn main() void {
    const a = heap.gpa();
    var u = Value{ .table = .{} };
    u.table.put(a, 2, 3);
    switch (u) {
        .table => |*t| {
            defer t.deinit(a);
            for k, v in t.* { io.println($"{k} {v}"); }
            for k, *v in t.* { v.* += k; }
            for k, v in t { io.println($"{k} {v}"); }
        },
        .n => {},
    }
    var m: ArrayHashMap([]const u8, u32) = .{};
    defer m.deinit(a);
    m.put(a, "a", 1);
    io.println($"{total(&m) * 10}");
}
