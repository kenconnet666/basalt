// main 返回 !u8：没出错的是退出码
// #output: 3
// #exit: 3
import std.io;

fn count(ok: bool) !u8 {
    if (!ok) return error.none;
    return 3;
}

pub fn main() !u8 {
    const n = try count(true);
    io.println($"{n}");
    return n;
}
