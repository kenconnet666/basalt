// 几处照别的语言的习惯写的：get 给个没有时的值、文字当真假、可能出错的值直接打印

import std.core.collections.{HashMap};
import std.io;

fn grade(n: i32) ![]const u8 {
    if (n < 0) return error.negative;
    return if (n > 60) "pass" else "fail";
}

fn report(counts: *const HashMap([]const u8, i32), line: []const u8) void {
    const n = counts.get("a", 0); // #error(S010): 'HashMap([]const u8, i32).get' takes 1 argument, got 2
    if (!line) io.println("empty"); // #error(S002): whether it has anything in it is 'xs.len != 0'
    io.println($"{grade(n)}"); // #error(S002): it may be an error, so put 'try' in front
}

//* 两头各占一行的才是块注释；一行里收了的这种是普通注释 *//
fn sums(a: *[3]i32, b: [3]i32, most: ?i32) i32 {
    a.* += b; // #error(S002): an array is worked on element by element, 'for *x, y in &a, b { x.* += y; }'
    return #max(most, 1); // #error(S002): it may be null: give a default with '??'
}

const Head = extern struct { sum: u32, key: u32 }; // #error(P001): a struct is laid out the way C does it already: leave 'extern' out

fn head_size(m: *HashMap([]const u8, u32)) usize {
    if (m.fetch_remove("a")) |e| _ = e; // #error(S012): 'remove_entry'
    return #size_of(Head);
}
