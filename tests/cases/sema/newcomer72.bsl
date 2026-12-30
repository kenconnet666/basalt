// 新手写的程序（第七十二批，2026-12-30，写一个读 git 仓库的工具时撞到的）：十六进制文字读回字节、整数除法的内建、第一行、一段接到列表后面
import std.core.bytes;
import std.core.collections.{List, RawList};
import std.core.mem;

fn id_of(text: []const u8) ![20]u8 {
    var id: [20]u8 = undefined;
    _ = try bytes.from_hex(&id, text); // #error(S012): module 'bytes' has no 'from_hex': 'const n = try hex.decode(&buf, text)' (import std.core.hex)
    return id;
}

fn zone(n: i32) i32 {
    return #div_trunc(n, 100) * 60 + n % 100; // #error(S001): unknown builtin '#div_trunc': 'a / b' of integers drops the fraction, toward zero; 'num.div_floor(a, b)' rounds down
}

fn subject(message: []const u8) []const u8 {
    return message.lines().next() ?? ""; // #error(S016): the first line is 'message.before("\n")'
}

fn copy(a: mem.Allocator, out: *RawList(u8), base: []const u8, at: usize, n: usize) void {
    out.append(a, base[at .. at + n]); // #error(S012): RawList(u8) has no method 'append': several go on the end with 'append_slice', one with 'push'
}

fn copy_all(out: *List(u32), base: []const u32) void {
    out.append(base[1..]); // #error(S012): List(u32) has no method 'append': several go on the end with 'append_slice', one with 'push'
}

const Rows = struct { first: usize, count: usize, height: f32 = 20, gap: f32 = 0, wide: bool = false, dark: bool = false, step: u32 = 1, of: u32 = 0, on: bool = true };

fn show(r: Rows(u32)) usize { // #error(S018): 'Rows' is a type already, it takes no arguments: write 'Rows'
    const other = Rows{ .first = 0, .count = 1, .initial = 3 }; // #error(S012): Rows has no field 'initial': it has 'first', 'count', 'height', 'gap', 'wide', 'dark', 'step', 'of', 'on'
    return r.first + other.first;
}
