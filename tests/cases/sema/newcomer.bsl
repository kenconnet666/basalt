// 照着别的语言、照着猜写出来的（2026-12-26 写入门教程时自己撞上的）：都说得出这里怎么写，后面照常查
import std.io;
import std.core.collections.{HashMap};
import std.core.mem;

fn two() .{ i32, i32 } {
    return .{ 1, 2 };
}

const Row = struct { i32, []const u8 }; // #error(P001): a tuple's type is written '.{ A, B }'

fn table(n: usize) [n]u32 { // #error(S001): unknown name 'n': the parameter has its value only when the program runs; one used in a type is written 'comptime n: …'
    _ = n;
    return undefined;
}

const Point = struct { x: i32, y: i32 };

pub fn main() void {
    const a, const b = two(); // #error(P001): taking a tuple or an array apart is written '.{ a, b }'
    const c, d = two(); // #error(P001): taking a tuple or an array apart is written '.{ a, b }'
    const e = 1, f = 2; // #error(P001): each name gets its own declaration
    io.println($"{a} {b} {c} {d}");
    comptime for x in #fields(Point) { io.println(x.name); } // #error(P001): a loop takes no 'comptime'
    const row: Row = .{ 1, "a" };
    io.println(row.1);
    if ("a" < "b") io.println(""); // #error(S002): can't compare []const u8 with '<': strings are put in order with 'a.compare(b) < 0'
    var m: HashMap([]const u8, u32) = .{};
    m.entry(mem.c_allocator(), "a", 0).* += 1; // #error(S012): HashMap([]const u8, u32) has no method 'entry': 'm.get_or_put(a, key, value)' gives a pointer to the value
    var n: usize = 3;
    n += 1;
    var buf: [n]u8 = undefined; // #error(S019): an array length must be a compile-time constant (one known only when the program runs: 'mem.alloc(a, T, n)')
    buf[n] = 1;
}
