// 新手常撞的几处：当下标的变量该写 usize、区间不是值、单个字节也能 in 一段字节
import std.io;

fn indexes(xs: []const i32) i32 {
    var i = 1; // #error(S006): write it: 'var i: usize = …' (it's used as an index)
    var n = 0; // #error(S006): write it: 'var n: i32 = …'
    const a = xs[i];
    n += 1;
    return a + n;
}

pub fn main() void {
    const c: u8 = 'b';
    const s: []const u8 = "bob";
    io.println($"{c in s} {'z' as u8 in s} {"ob" in s} {c not in "xyz"}");
    io.println($"{indexes(&.{ 1, 2, 3 })}");
}

fn addresses(s: []const u8, n: usize) void {
    _ = s.ptr as usize; // #error(S002): an address as a number is '#int_from_ptr(p)' (a usize), not 'as'
    _ = n as *u8; // #error(S002): a pointer from an address is '#ptr_from_int(*u8, n)', not 'as'
}
