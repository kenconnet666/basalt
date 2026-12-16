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
import std.io;
import std.core.mem;
import std.core.regex;

fn show(m: ?regex.Match, s: []const u8) []const u8 {
    if (m) |x| return s[x.start..x.end];
    return "none";
}

fn err_name(p: []const u8) []const u8 {
    const a = mem.c_allocator();
    var re = regex.compile(a, p) catch |e| return #error_name(e);
    re.deinit();
    return "ok";
}

pub fn main() anyerror!void {
    const a = mem.c_allocator();

    var email = regex.compile(a, "([a-z]+)@([a-z]+)\\.com") catch |err| return err;
    const text = "mail: bob@example.com!";
    const m = email.find(text) orelse { email.deinit(); return error.no_match; };
    io.println($"email {m.group(text, 1) orelse "?"} {m.group(text, 2) orelse "?"}");

    var full = regex.compile(a, "a|ab") catch |err| { email.deinit(); return err; };
    var digits = regex.compile(a, "\\d+") catch |err| { full.deinit(); email.deinit(); return err; };
    var empty = regex.compile(a, "x*") catch |err| { digits.deinit(); full.deinit(); email.deinit(); return err; };
    io.println($"full {full.matches("ab")} {full.matches("abc")} {digits.matches("0042")} {empty.matches("")}");

    var greedy = regex.compile(a, "<.+>") catch |err| { empty.deinit(); digits.deinit(); full.deinit(); email.deinit(); return err; };
    var lazy = regex.compile(a, "<.+?>") catch |err| { greedy.deinit(); empty.deinit(); digits.deinit(); full.deinit(); email.deinit(); return err; };
    const tags = "<a><b>";
    io.println($"greedy {show(greedy.find(tags), tags)} lazy {show(lazy.find(tags), tags)}");

    var num = regex.compile(a, "[0-9]+") catch |err| { lazy.deinit(); greedy.deinit(); empty.deinit(); digits.deinit(); full.deinit(); email.deinit(); return err; };
    const nums = "1 22 333";
    var count: usize = 0;
    var last: usize = 0;
    var at: usize = 0;
    while (num.find_at(nums, at)) |x| {
        count += 1;
        last = x.end - x.start;
        at = x.end;
    }
    var rep = regex.compile(a, "^(ab){2,3}$") catch |err| { num.deinit(); lazy.deinit(); greedy.deinit(); empty.deinit(); digits.deinit(); full.deinit(); email.deinit(); return err; };
    var hits: usize = 0;
    for s in ([_][]const u8{ "ab", "abab", "ababab", "abababab" }) {
        if (rep.find(s) != null) hits += 1;
    }
    io.println($"count {count} {last} {hits - 1}");

    var date = regex.compile(a, "\\d{4}-\\d\\d-[0-9]{2}") catch |err| { rep.deinit(); num.deinit(); lazy.deinit(); greedy.deinit(); empty.deinit(); digits.deinit(); full.deinit(); email.deinit(); return err; };
    const log = "at 2024-12-10: ok";
    var word = regex.compile(a, "\\bcat\\b") catch |err| { date.deinit(); rep.deinit(); num.deinit(); lazy.deinit(); greedy.deinit(); empty.deinit(); digits.deinit(); full.deinit(); email.deinit(); return err; };
    io.println($"class {show(date.find(log), log)} word={word.find("a cat.") != null} nob={word.find("concat") != null}");

    var alt = regex.compile(a, "(?:cat|dog)s?") catch |err| { word.deinit(); date.deinit(); rep.deinit(); num.deinit(); lazy.deinit(); greedy.deinit(); empty.deinit(); digits.deinit(); full.deinit(); email.deinit(); return err; };
    io.println($"alt {show(alt.find("my cat"), "my cat")} {show(alt.find("dog!"), "dog!")} {show(alt.find("bird"), "bird")}");

    var opt = regex.compile(a, "colou?r") catch |err| { alt.deinit(); word.deinit(); date.deinit(); rep.deinit(); num.deinit(); lazy.deinit(); greedy.deinit(); empty.deinit(); digits.deinit(); full.deinit(); email.deinit(); return err; };
    var neg = regex.compile(a, "[^ ]+$") catch |err| { opt.deinit(); alt.deinit(); word.deinit(); date.deinit(); rep.deinit(); num.deinit(); lazy.deinit(); greedy.deinit(); empty.deinit(); digits.deinit(); full.deinit(); email.deinit(); return err; };
    const end = "the end1234";
    const nm = neg.find(end) orelse { neg.deinit(); opt.deinit(); alt.deinit(); word.deinit(); date.deinit(); rep.deinit(); num.deinit(); lazy.deinit(); greedy.deinit(); empty.deinit(); digits.deinit(); full.deinit(); email.deinit(); return error.no_match; };
    io.println($"opt {show(opt.find("colour"), "colour")} {show(opt.find("color"), "color")} {nm.end - nm.start}");

    io.println($"errors {err_name("(ab")} {err_name("*a")} {err_name("[z-a]")}");

    // (a*)*b 对一长串 a：回溯的引擎指数级，Pike VM 线性
    var evil = regex.compile(a, "(a*)*b") catch |err| { neg.deinit(); opt.deinit(); alt.deinit(); word.deinit(); date.deinit(); rep.deinit(); num.deinit(); lazy.deinit(); greedy.deinit(); empty.deinit(); digits.deinit(); full.deinit(); email.deinit(); return err; };
    const many = mem.alloc(a, u8, 5000) catch |err| { evil.deinit(); neg.deinit(); opt.deinit(); alt.deinit(); word.deinit(); date.deinit(); rep.deinit(); num.deinit(); lazy.deinit(); greedy.deinit(); empty.deinit(); digits.deinit(); full.deinit(); email.deinit(); return err; };
    mem.set(many, 'a');
    io.println($"linear {evil.find(many) == null}");
    mem.free(a, many);
    evil.deinit();
    neg.deinit();
    opt.deinit();
    alt.deinit();
    word.deinit();
    date.deinit();
    rep.deinit();
    num.deinit();
    lazy.deinit();
    greedy.deinit();
    empty.deinit();
    digits.deinit();
    full.deinit();
    email.deinit();
}
