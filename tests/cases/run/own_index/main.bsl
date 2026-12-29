// 自己包的 index.bsl：import own.{…}、import own、import own.名字
// #output: 8 8
import std.io;
import own.{disc};

pub fn main() void {
    const s = disc(4);
    io.println($"{s.w} {s.h}");
}
