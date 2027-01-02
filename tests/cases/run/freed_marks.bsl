// debug 档读到放掉的、没给过值的内存：panic、崩溃时说出来（0xdd / 0xaa 是填的记号）
// #not: wasm32, runner, i686, armv7（没有子进程；模拟器里起不了自己；32 位上 0xdddddddd 可能正好有东西，读它不一定崩）
// #output: 221 (0xdd…: read from memory that was already freed) is not a value of the enum Op
// #output: 170 (0xaa…: read from memory nothing was put in yet, 'undefined') is not a value of the enum Op
// #output: 9 is not a value of the enum Op
// #output: is out of bounds for length 15987178197214944733 (0xdd…: read from memory that was already freed)
// #output: crash: access violation
// #output: (0xdd…: read from memory that was already freed)
import std.core.mem;
import std.heap;
import std.io;
import std.io.process;

const Op = enum(u8) { add, sub, mul };
const Node = struct { pad: [6]u64, next: *u64, xs: []const u32 };

@inline(.never)
fn op_of(p: *const u8) Op { return p.* as Op; }

@allow(.freed) fn go(which: []const u8) void {
    const a = heap.gpa();
    const p = mem.alloc(a, u8, 64);
    const n = mem.create(a, Node);
    switch (which) {
        "freed" => { mem.free(a, p); _ = op_of(&p.ptr[40]); },
        "fresh" => { var x: [4]u8 = undefined; _ = op_of(&x[1]); },
        "nine" => { p[0] = 9; _ = op_of(&p[0]); },
        "length" => { const at = n; mem.destroy(a, n); io.println($"{at.xs[~(0 as usize) - 3]}"); },
        else => { const at = n; mem.destroy(a, n); io.println($"{at.next.*}"); },
    }
}

pub fn main() !void {
    const a = heap.gpa();
    var args = try process.args(a);
    defer args.deinit(a);
    if (args.list.len > 1) return go(args.list[1]);
    for w in [_][]const u8{ "freed", "fresh", "nine", "length", "crash" } {
        var r = try process.run(io.blocking(), a, .{ .argv = &.{ args.list[0], w } });
        defer r.deinit(a);
        io.println($"{r.stderr}");
    }
}
