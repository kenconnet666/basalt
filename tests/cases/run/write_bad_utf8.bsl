// 不是 UTF-8 的字节当文字写：JSON、TOML、YAML 写出来的都是合法的（坏的各换成 U+FFFD），读得回来（2027-01-01；以前原样写出去，别的程序整份读不了）
// #output: {"k":"a�b汉��"}
// #output: k = "a�b汉��"
// #output: k: a�b汉��
// #output: true true true
import std.core.json;
import std.core.mem;
import std.core.text;
import std.core.toml;
import std.core.yaml;
import std.io;

pub fn main() !void {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const V = struct { k: []const u8 };
    const v = V{ .k = "a\xffb汉\xe6\xb1" };
    const all = .{ try json.to_text(a, v), try toml.to_text(a, v), try yaml.to_text(a, v) };
    for s in all { io.println($"{s.trim_end()}"); }
    const want = text.to_valid(a, v.k);
    io.println($"{(try json.parse(V, a, all.0)).k == want} {(try toml.parse(V, a, all.1)).k == want} {(try yaml.parse(V, a, all.2)).k == want}");
}
