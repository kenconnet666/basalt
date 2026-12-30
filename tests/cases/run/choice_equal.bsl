// #output: true false true false true true false | 2 b 7 | true
// #release
// 几种之一直接比相等、当键（2026-12-30）：是同一种、内容一样；和元组一样不用写 @derive
import std.core.collections.{HashMap};
import std.core.mem;
import std.io;

const Key = i64 | []const u8;

fn key(n: i64) Key { return n; }

pub fn main() void {
    const five = key(5);
    const word: Key = "x";
    const maybe: ?Key = "x"[0..1];
    const none: ?Key = null;
    io.print($"{five == key(5)} {five == word} {maybe == word} {none == word} {five != word} {five == 5} {word == "y"} | ");
    const a = mem.c_allocator();
    var m: HashMap(Key, []const u8) = .{};
    defer m.deinit(a);
    m.put(a, 7, "a");
    m.put(a, "seven", "7");
    m.put(a, 7 as i64, "b");
    io.print($"{m.len()} {m.get(7).!} {m.get("seven").!} | ");
    const pair = .{ five, word };
    io.println($"{pair == .{ key(5), word }}");
}
