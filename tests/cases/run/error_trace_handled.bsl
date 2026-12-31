// #exit: 1
// #output: else: not_found 'gone/1.txt'
// #output: after else: ''
// #output: catch: not_found 'gone/2.txt'
// #output: after catch: ''
// #output: value: 'gone/4.txt', then ''
// #output: stored: full ''
// #output: error.refused: 'disk 3'
// #not-output: read_file
// #not-output: Io.stat
// #not: wasm32（wasm 上不记）
// #release
// 处理掉了的错误（catch、else |e| 走到底）不留在来路和附着的话里：后面交出去的那个要是存着的（别的线程做完带回来的、
// 结构体里放着的），说的、经过的只有它自己的。2026-12-30 写一个小 make 时撞上：建目录失败，报的是早先没读到的状态文件
import std.core.mem;
import std.diag;
import std.heap;
import std.io;

const Stored = struct { result: !i32 };

fn stored(s: *const Stored) !i32 { return s.result; }

// 在池里的线程上跑
fn broken(n: i32) !i32 {
    errdefer diag.error_about("disk 3");
    return if (n > 0) error.refused else n;
}

var buf: [64]u8 = undefined;

fn said() []const u8 { return diag.error_said(&buf); }

pub fn main() !void {
    const a = heap.gpa();
    const fs = io.blocking();
    if (io.read_file(fs, a, "gone/1.txt")) |s| mem.free(a, s) else |e| io.println($"else: {e} '{said()}'");
    io.println($"after else: '{said()}'");
    const kind = io.read_file(fs, a, "gone/2.txt") catch |e| {
        io.println($"catch: {e} '{said()}'");
        return broken_later(fs);
    };
    mem.free(a, kind);
}

fn broken_later(_: io.Io) !void {
    _ = io.blocking().stat("gone/3.txt") catch {};
    io.println($"after catch: '{said()}'");
    const what = if (io.blocking().stat("gone/4.txt")) |_| "" else |_| said(); // 值先算好，再清
    io.println($"value: '{what}', then '{said()}'");
    const s = Stored{ .result = error.full };
    if (stored(&s)) |_| {} else |e| io.println($"stored: {e} '{said()}'");
    try io.run(|fs| => {
        _ = fs.stat("gone/5.txt") catch null;
        _ = try io.run_blocking(fs, broken, .{1});
    });
}
