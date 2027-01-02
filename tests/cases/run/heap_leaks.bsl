// basalt run --leaks（BASALT_LEAKS=1）：debug 档的 heap.gpa() 每块记着在哪要的。程序结束时说还有什么没放，同一行要的合成一条；
// 放了两次当场停下。没设的照平常
// #not: wasm32, runner
// #output: --- leaky
// #output: leaks: 4 blocks (424 bytes) from heap.gpa() not freed when the program ended
// #output: 400 bytes, allocated at tests/cases/run/heap_leaks.bsl:30 (heap_leaks.squares), called from tests/cases/run/heap_leaks.bsl:39 (heap_leaks.child)
// #output: 24 bytes in 3 blocks, allocated at tests/cases/run/heap_leaks.bsl:22 (heap_leaks.show), called from tests/cases/run/heap_leaks.bsl:38 (heap_leaks.child)
// #output: --- clean
// #output: leaks: none, everything from heap.gpa() was freed
// #output: --- twice
// #output: freed twice: 12 bytes allocated at tests/cases/run/heap_leaks.bsl:44 (heap_leaks.child)
// #output: --- off: 0 bytes said
import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import std.heap;
import std.io;
import std.io.process;

fn show(a: mem.Allocator, n: u32) void {
    for i in [0..n) {
        const s = fmt.alloc_print(a, $"number {i}"); // 每轮漏一块
        _ = #black_box(s);
    }
}

fn squares(a: mem.Allocator, n: u32) []u32 {
    var xs = List(u32).init(a);
    for i in [0..n) { xs.push(i * i); }
    return xs.to_owned_slice();
}

@allow(.freed) // 故意放两次
fn child(what: []const u8) void {
    const a = heap.gpa();
    switch (what) {
        "leaky" => {
            show(a, 3);
            const xs = squares(a, 100);
            _ = #black_box(xs.len);
        },
        "clean" => { const xs = squares(a, 100); mem.free(a, xs); },
        "twice" => {
            const xs = mem.alloc(a, u32, 3);
            mem.free(a, xs);
            mem.free(a, #black_box(xs));
        },
        else => {},
    }
}

fn parent() !void {
    const a = heap.gpa();
    const fs = io.blocking();
    const me = (try process.exe_path(a)).!;
    defer mem.free(a, me);
    const on = [_]process.EnvVar{.{ .name = "BASALT_LEAKS", .value = "1" }};
    for what in [_][]const u8{ "leaky", "clean", "twice" } {
        var r = try process.run(fs, a, .{ .argv = &.{ me, what }, .env = &on }, .{});
        defer r.deinit(a);
        io.println($"--- {what}");
        io.print($"{r.stderr}");
    }
    var r = try process.run(fs, a, .{ .argv = &.{ me, "leaky" } }, .{});
    defer r.deinit(a);
    io.println($"--- off: {r.stderr.len} bytes said");
}

pub fn main() !void {
    const a = heap.gpa();
    var args = try process.args(a);
    defer args.deinit(a);
    if (args.list.len > 1) child(args.list[1]) else try parent();
}
