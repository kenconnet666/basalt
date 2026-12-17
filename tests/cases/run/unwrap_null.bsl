// x.? 取没有值的可选：debug 档 panic，打出 .bsl 里的位置
// #exit: 101
// #output: panic: unwrapped an empty optional ('.!')
// #output: at tests/cases/run/unwrap_null.bsl:18
import std.io;

fn find(xs: []const u8, want: u8) ?usize {
    for x, i in xs, [0..) {
        if (x == want) return i;
    }
    return find_none();
}

fn find_none() ?usize { return null; }

pub fn main() void {
    io.println($"{find("abc", 'b').?}");
    io.println($"{find("abc", 'z').?}");
}
