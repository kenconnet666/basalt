// 写一个并行构建器时自己撞上的（2026-12-28）：说得出少的是哪个参数、分配器能标 @arena、分支里的 for 要花括号
import std.core.collections.{List};
import std.core.mem;
import std.core.time;
import std.heap;
import std.io;
import std.io.path;

const Plan = struct {
    a: mem.Allocator,

    fn words(self: *Plan, text: []const u8) []const []const u8 {
        var out = List([]const u8).init(self.a); // #error(S106): 'out' has a 'deinit' but is never released
        for w in text.split_whitespace() { out.push(w); }
        return out.items;
    }
};

fn save(a: mem.Allocator, file: []const u8, text: []const u8) !void {
    try io.write_atomic(io.blocking(), file, text); // #error(S010): pass one after it: 'io.blocking(), a, …'
    var w = try io.Watcher.init(a, ".", .{ .recursive = true }); // #error(S010): 'io' says how it waits: pass 'io.blocking()' first
    defer w.deinit(io.blocking());
    const dir = path.parent(file) ?? "."; // #error(S002): '??' needs an optional on the left, found []const u8: it always has a value
    _ = dir;
    const base = path.basename(file); // #error(S001): write 'path.file_name(file)'
    _ = base;
}

fn count(kind: []const u8, xs: []const u32) u32 {
    var n: u32 = 0;
    switch (kind) {
        "sum" => for x in xs n += x, // #error(P001): the body of a 'for' is in braces
        else => n = 1,
    }
    return n;
}

pub fn main() !void {
    var p = Plan{ .a = heap.gpa() };
    const lens = p.words("ab c").map(p.a, |w| => w.len); // #error(S012): chains start from 'seq.items(xs)'
    _ = lens;
    const start = time.Instant.now();
    try save(heap.gpa(), p.words("x y")[0], "hi");
    io.println($"{count("sum", &.{ 1, 2 })} {start.elapsed().as_ms()}"); // #error(S012): did you mean 'ms'
}
