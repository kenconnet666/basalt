// 写 diff / patch / merge 小工具时自己撞上的（2026-12-28）：都给得出能直接换上的写法
import std.core.fmt;
import std.core.mem;
import std.heap;
import std.io;
import std.io.process.cli;

const Hunk = struct { at: usize = 0, n: usize = 0, text: []const u8 = "" };

const Args = struct {
    @cli.positional() file: []const u8, // #error(S012): one without is given by its place
    quiet: bool = false,
};

fn header(line: []const u8) ?Hunk {
    const got = line.scan("@@ -{usize},{usize} @@") ?? return null; // #error(S012): it's 'fmt.scan
    return .{ .at = got.0, .n = got.1 };
}

fn named(h: Hunk, a: mem.Allocator) Hunk {
    const said = $"line {h.at}".alloc(a); // #error(S012): text put together in an allocator is 'fmt.alloc_print(a, $"line {h.at}")'
    return Hunk{ ...h, .text = said }; // #error(P001): the fields that aren't written come from another value with two dots
}

fn bad() void {
    _ = fmt.scan("{usize", "1"); // #error(S029): this '{' is never closed
    _ = fmt.scan("{int}", "1"); // #error(S029): 'int' isn't read here
    _ = fmt.scan("{}{}", "1"); // #error(S029): nothing between them tells where the text before this one ends
}

pub fn main() void {
    const w = io.stdout();
    var out = w.buffered(); // #error(S012): give it a buffer of your own
    _ = &out;
    const both = mem.concat(heap.gpa(), i32, .{ &[_]i32{1}, &[_]i32{2} }); // #error(S012): it's written '.{ &[_]i32{1}, &[_]i32{2} }.concat(heap.gpa())'
    _ = both;
    _ = named(header("@@ -1,2 @@") ?? .{}, heap.gpa());
    bad();
    _ = Args{ .file = "" };
}
