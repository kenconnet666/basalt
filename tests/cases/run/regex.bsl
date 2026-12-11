// std.core.regex（std.md 第 5 节）：Pike VM 的线性时间匹配、捕获组、贪婪和懒的重复、字符类、断言、写法错
// #output: email bob example
// #output: full true false true true
// #output: greedy <a><b> lazy <a>
// #output: count 3 3 1
// #output: class 2024-12-10 word=true nob=false
// #output: alt cat dog none
// #output: opt colour color 7
// #output: errors syntax syntax syntax
// #output: linear true
import std.core.io;
import std.core.mem;
import std.core.regex;

fn show(m: ?regex.Match, s: []const u8) []const u8 {
    if (m) |x| return s[x.start..x.end];
    return "none";
}

fn err_name(p: []const u8) []const u8 {
    const a = mem.c_allocator();
    var re = regex.compile(a, p) catch |e| return #error_name(e);
    re.deinit(a);
    return "ok";
}

pub fn main() !void {
    const a = mem.c_allocator();

    var email = try regex.compile(a, "([a-z]+)@([a-z]+)\\.com");
    defer email.deinit(a);
    const text = "mail: bob@example.com!";
    const m = email.find(text) orelse return error.no_match;
    io.println($"email {m.group(text, 1) orelse "?"} {m.group(text, 2) orelse "?"}");

    var full = try regex.compile(a, "a|ab");
    defer full.deinit(a);
    var digits = try regex.compile(a, "\\d+");
    defer digits.deinit(a);
    var empty = try regex.compile(a, "x*");
    defer empty.deinit(a);
    io.println($"full {full.matches("ab")} {full.matches("abc")} {digits.matches("0042")} {empty.matches("")}");

    var greedy = try regex.compile(a, "<.+>");
    defer greedy.deinit(a);
    var lazy = try regex.compile(a, "<.+?>");
    defer lazy.deinit(a);
    const tags = "<a><b>";
    io.println($"greedy {show(greedy.find(tags), tags)} lazy {show(lazy.find(tags), tags)}");

    var num = try regex.compile(a, "[0-9]+");
    defer num.deinit(a);
    const nums = "1 22 333";
    var count: usize = 0;
    var last: usize = 0;
    var at: usize = 0;
    while (num.find_at(nums, at)) |x| {
        count += 1;
        last = x.end - x.start;
        at = x.end;
    }
    var rep = try regex.compile(a, "^(ab){2,3}$");
    defer rep.deinit(a);
    var hits: usize = 0;
    for ([_][]const u8{ "ab", "abab", "ababab", "abababab" }) |s| {
        if (rep.find(s) != null) hits += 1;
    }
    io.println($"count {count} {last} {hits - 1}");

    var date = try regex.compile(a, "\\d{4}-\\d\\d-[0-9]{2}");
    defer date.deinit(a);
    const log = "at 2024-12-10: ok";
    var word = try regex.compile(a, "\\bcat\\b");
    defer word.deinit(a);
    io.println($"class {show(date.find(log), log)} word={word.find("a cat.") != null} nob={word.find("concat") != null}");

    var alt = try regex.compile(a, "(?:cat|dog)s?");
    defer alt.deinit(a);
    io.println($"alt {show(alt.find("my cat"), "my cat")} {show(alt.find("dog!"), "dog!")} {show(alt.find("bird"), "bird")}");

    var opt = try regex.compile(a, "colou?r");
    defer opt.deinit(a);
    var neg = try regex.compile(a, "[^ ]+$");
    defer neg.deinit(a);
    const end = "the end1234";
    const nm = neg.find(end) orelse return error.no_match;
    io.println($"opt {show(opt.find("colour"), "colour")} {show(opt.find("color"), "color")} {nm.end - nm.start}");

    io.println($"errors {err_name("(ab")} {err_name("*a")} {err_name("[z-a]")}");

    // (a*)*b 对一长串 a：回溯的引擎指数级，Pike VM 线性
    var evil = try regex.compile(a, "(a*)*b");
    defer evil.deinit(a);
    const many = try mem.alloc(a, u8, 5000);
    defer mem.free(a, many);
    mem.set(many, 'a');
    io.println($"linear {evil.find(many) == null}");
}
