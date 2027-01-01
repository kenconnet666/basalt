// 写经营报表时撞出来的几处，提示要给得出现成的写法（2026-12-31）
import std.core.mem;
import std.io;

const P = struct { name: []const u8, year: i32 };

fn shown(a: mem.Allocator, p: *const P, xs: []const u32) void {
    const r = .{ p.name, .total = 3 as i32, p.year }; // #error(S002): a struct literal names every field (or none: a tuple): '.name = p.name'
    _ = r;
    for x in xs.items { _ = x; } // #error(S012): []const u32 is the items itself, there's no '.items' to take
    _ = a.text($"{p.year}"); // #error(S012): text made in it is 'fmt.alloc_print(a, $"…{x}…")'
    io.println($"{p.year:.2e}"); // #error(S002): 'e' writes a float as 1.235e-5, this is i32: make it a float, 'x as f64'
}

pub fn main() void {
    shown(mem.c_allocator(), &.{ .name = "x", .year = 1 }, &.{ 1, 2 });
}
