// 照别的语言的习惯写的：错误集写法的返回类型、分支里的区间、整条路径写的标准库名字
import std.io;

const Failed = error{ bad }; // #error(P001): error sets are gone

fn one(p: *i32) Failed!*i32 { return p; } // #error(P001): error sets are gone: write '!T'
fn two(p: *i32) Failed![]const u8 { _ = p; return ""; } // #error(P001): error sets are gone: write '!T'

pub fn main() void {
    const c: u8 = '7';
    if (c.is_digit()) io.println("digit"); // #error(S012): u8 has no method 'is_digit': one byte of text is looked at with the functions of std.core.text.ascii
    switch (c) {
        '0'...'9' => io.println("digit"), // #error(P001): write a closed interval as 'in [lo..hi]'
        'a'..='z' => io.println("lower"), // #error(P001): write a closed interval as 'in [lo..hi]'
        'A'..'Z' => io.println("upper"), // #error(P001): a range in a switch prong is 'in [lo..hi)'
        else => {},
    }
}
