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
