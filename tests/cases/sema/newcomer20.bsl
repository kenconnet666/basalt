// 照直觉写泛型的缓存、二进制的文件头、日志分析撞到的（2026-12-27）：函数不是方法的直接写出整个怎么调，一段赋成一串的是 mem.copy
// #command: check
import std.core.collections.{List};
import std.core.regex.{Regex};
import std.core.text;
import std.heap;
import std.io.fs;

const Row = struct { n: u32 };

const State = union(enum) { idle, done: u32 };

fn wide(c: char) bool { // #error(S001): unknown type 'char': a character is a number here: a code point is a 'u32'
    return c > 0x7f;
}

const Short = struct { magic: [2]u8 = "BMP" }; // #error(S002): this text is 3 bytes, [2]u8 holds 2

pub fn main() !void {
    const a = heap.gpa();
    const p = a.create(Row); // #error(S012): 'mem.create' is a function, not a method: write 'mem.create(a, Row)' (import std.core.mem)
    a.free(p); // #error(S010): with types it's a function of that module: 'mem.free(a, p)' (import std.core.mem)
    var line: [6]u8 = undefined;
    line[0..3] = .{ 1, 2, 3 }; // #error(S009): part of an array is copied over: 'mem.copy(line[0..3], &.{ 1, 2, 3 })'
    var rows = List(Row).init(a);
    defer rows.deinit();
    const n = rows.count(|r| => r.n > 1); // #error(S012): write 'seq.items(rows.items).filter(…).count()' (import std.core.seq)
    const f = try fs.create("x.bin"); // #error(S012): a file is opened by an Io: 'io.blocking().open(path, .{})' to read, 'io.blocking().create(path)' to write a new one
    var re = try Regex.compile(a, "a+"); // #error(S012): it's a function of its module, 'regex.compile(…)'
    _ = .{ n, f, &re };
    const s = State{ .done = 1 };
    if (s == .done) |x| _ = x; // #error(S002): what a variant holds is taken with 'is': 'if (s is .done x) …'
    var b = StringBuilder.init(a); // #error(S001): unknown name 'StringBuilder': text that grows is a 'List(u8)'
    _ = text.unicode; // #error(S012): Unicode is in this module itself: 'text.chars(s)'
    const arena = heap.Arena; // #error(S017): 'Arena' is not pub in module 'heap': an arena is in std.core.mem
    _ = .{ &b, arena };
}
