// 指针的类型里不写对齐（Zig 的 *align(1) T）；按文字查的表；别的模块自己用着的 import；一行字重复几遍
import std.core.collections.{StringMap}; // #error(S012): a map keyed by text is 'HashMap([]const u8, V)'
import std.io;

const Head = struct { a: u16, b: u32 };

fn head(p: [*]u8) *align(1) Head { return p as *anyopaque as *Head; } // #error(P001): a pointer's type doesn't say how it's aligned
fn rest(p: []align(16) u8) usize { return p.len; } // #error(P001): a pointer's type doesn't say how it's aligned

pub fn main() void {
    const a = io.fmt.alloc_print; // #error(S017): 'io' uses 'fmt' itself but doesn't pass it on: import it here, 'import std.core.fmt;'
    const line = "ab" ** 3; // #error(S012): a piece of text is 's.repeat(a, n)'
    _ = .{ head, rest, a, line };
}
