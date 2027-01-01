// 照着 Rust、Zig、C++ 的习惯写：拿着指针直接问是哪一种（2026-12-31；以前让人改成 ==，改了还是错）
import std.core.mem;

const V = union(enum) { a: i32, b: []const u8, c };
const Kind = enum { x, y };

fn bind(p: *const V) i32 { return if (p is .a n) n else 0; } // #error(S002): ask about what it points at, 'p.*'
fn ask(p: *const V) bool { return p is .c; } // #error(S002): ask about what it points at, 'p.*'
fn none(p: *?i32) bool { return p is null; } // #error(S002): this is a pointer (*?i32): ask about what it points at, 'p.*'
fn same(p: *const Kind) bool { return p == .x; } // #error(S002): ask about what it points at, 'p.*'
fn other(p: *const Kind) bool { return .x != p; } // #error(S002): ask about what it points at, 'p.*'
fn each(all: []V) usize {
    var n: usize = 0;
    for *v in all { if (v is .c) n += 1; } // #error(S002): ask about what it points at, 'v.*'
    return n;
}
fn change(p: *Kind) void { p.* = .y; }

fn inside(a: mem.Allocator, line: []const u8) usize {
    var dir = mem.dupe(a, u8, line);
    if (line.starts_with("/")) dir = line[1..]; // #error(S002): 'dir' is a []u8 because its first value is one, and this is read-only ([]const u8): to hold both, write 'var dir: []const u8 = …'
    var told: []u8 = dir;
    told = line; // #error(S002): it's read-only: a '[]const' slice can't become a writable one
    return dir.len + told.len;
}

pub fn main() void {
    _ = inside(mem.c_allocator(), "/x");
    var all = [_]V{ .c, .{ .a = 1 } };
    var k: Kind = .x;
    var maybe: ?i32 = null;
    _ = bind(&all[0]);
    _ = ask(&.c);
    _ = none(&maybe);
    _ = same(&k);
    _ = other(&.y);
    _ = each(&all);
    change(&.x); // #error(S016): can't take the address of this value
}
