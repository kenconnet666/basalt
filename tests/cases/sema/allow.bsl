// @allow(.种类)：就地消掉警告（syntax.md 第 4.1 节、build.md 第 4.5 节）——管它写在的那个 import / 声明 / 字段 / 局部变量 / 循环，
// 连同上面的文档注释；没写到的、种类不对的照报
@allow(.unused_import)
import std.core.io;

import std.core.mem; // #error(S102): never used

@allow(.naming)
const Like_C: u32 = 1;

const Other_Name: u32 = 2; // #error(S107): should be snake_case

// 概要
// @param nothing 没有这个参数
@allow(.doc)
fn documented(x: u32) u32 {
    return x + Like_C + Other_Name;
}

@allow(.unused, .unused_result)
fn quiet(unused: u32) void {
    const y: u32 = 1;
    documented(2);
}

fn partly() void {
    @allow(.unused)
    const a: u32 = 1;
    const b: u32 = 2; // #error(S103): 'b' is never used
    @allow(.naming) // 种类不对：没消掉
    const c: u32 = 3; // #error(S103): 'c' is never used
}

const Point = struct {
    @allow(.naming)
    Odd_Field: u32 = 0,
    Bad_Field: u32 = 0, // #error(S107): should be snake_case
};

pub fn main() void {
    quiet(1);
    partly();
    _ = Point{};
}
