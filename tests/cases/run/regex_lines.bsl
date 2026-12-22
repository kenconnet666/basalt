// std.core.regex：(?m) 让 ^ $ 认每一行，(?s) 让 . 也认换行，标志合着写、关掉、只管一组
// #output: plain 1 lines 3
// #output: ends 3 8 12
// #output: dot ab dotall ab|cd
// #output: group A|b end 2
// #output: errors syntax syntax syntax ok
// #output: static 2
import std.io;
import std.core.mem;
import std.core.regex;

fn count(p: []const u8, s: []const u8) !usize {
    var re = try regex.compile(mem.c_allocator(), p);
    defer re.deinit();
    var n: usize = 0;
    var at: usize = 0;
    while (at <= s.len) {
        const m = re.find_at(s, at) ?? break;
        n += 1;
        at = if (m.end > m.start) m.end else m.end + 1;
    }
    return n;
}

fn first(p: []const u8, s: []const u8) ![]const u8 {
    var re = try regex.compile(mem.c_allocator(), p);
    defer re.deinit();
    const m = re.find(s) ?? return "none";
    return s[m.start..m.end].replace(mem.c_allocator(), "\n", "|");
}

fn err_name(p: []const u8) []const u8 {
    var re = regex.compile(mem.c_allocator(), p) catch |e| return #error_name(e);
    re.deinit();
    return "ok";
}

pub fn main() !void {
    const text = "one\ntwo \nend";
    io.println($"plain {try count("^\\w+", text)} lines {try count("(?m)^\\w+", text)}");
    var re = try regex.compile(mem.c_allocator(), "(?m)$");
    defer re.deinit();
    io.print("ends");
    var at: usize = 0;
    while (at <= text.len) {
        const m = re.find_at(text, at) ?? break;
        io.print($" {m.start}");
        at = m.end + 1;
    }
    io.println("");
    io.println($"dot {try first("a.*", "ab\ncd")} dotall {try first("(?s)a.*", "ab\ncd")}");
    io.println($"group {try first("(?im:^a$)\\nb", "x\nA\nb") } end {try count("(?m)b$(?-m)", "b\nb")}");
    io.println($"errors {err_name("(?m")} {err_name("(?-)")} {err_name("(?x)a")} {err_name("(?ims-i)a")}");
    var st = regex.compile_static(mem.c_allocator(), "(?m)^b$");
    defer st.deinit();
    io.println($"static {st.find("a\nb\nc").!.start}");
}
