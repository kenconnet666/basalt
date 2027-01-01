// 照别的语言的习惯写，提示要说到点子上（2026-12-31，写全文搜索时撞出来的）
import std.core.fmt;

const Part = struct { words: u32 };

fn each(xs: []const []const u8, f: Fn([]const u8) void) void { for x in xs { f(x); } }

fn total(xs: []const []const u8) u32 {
    var n: u32 = 0;
    each(xs, |x| => { n += try fmt.parse_int(u32, x); }); // #error(S002): handle it here with 'catch', or let that parameter be 'Fn(…) !void'
    return n;
}

fn words(parts: []!Part) u32 {
    var n: u32 = 0;
    for *p in parts { n += p.words; } // #error(S002): this points at a !Part, which may be an error
    return n;
}

pub fn main() void {
    _ = total(&.{"1"});
    var parts = [_]!Part{error.bad};
    _ = words(&parts);
}
