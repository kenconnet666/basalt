// 判空的条件先起个名字再用（同 TypeScript 4.4）：判的东西以后变不了时，那一支里照样当非空用
// #output: tree 040000 | file 100644 | none
// #output: 7 0 | 3
// #output: both 12 | neither
import std.core.fmt;
import std.io;

const Entry = struct { mode: u32, name: []const u8, size: ?u32 = null };

fn shown(e: ?Entry, buf: []u8) []const u8 {
    const is_tree = e != null and e.mode == 0o40000;
    const is_file = e != null and !is_tree;
    if (is_tree) return fmt.buf_print(buf, $"{e.name} {e.mode:06o}") catch "";
    return if (is_file) fmt.buf_print(buf, $"{e.name} {e.mode:06o}") catch "" else "none";
}

fn size_of(e: Entry) u32 {
    const missing = e.size == null; // 形参底下的字段，没经过指针
    if (missing) return 0;
    return e.size + 1;
}

fn sum(a: ?u32, b: ?u32) ?u32 {
    const none = a == null or b == null;
    return if (!none) a + b else null;
}

pub fn main() void {
    var x: [32]u8 = undefined;
    var y: [32]u8 = undefined;
    io.println(
        $"{shown(.{ .mode = 0o40000, .name = "tree" }, &x)} | {shown(.{ .mode = 0o100644, .name = "file" }, &y)} | {shown(null, &x)}"
    );
    const three: ?u32 = 3;
    const has = three != null;
    const really = has; // 再起一个名字
    var n: u32 = 0;
    if (really) n = three;
    io.println($"{size_of(.{ .mode = 0, .name = "", .size = 6 })} {size_of(.{ .mode = 0, .name = "" })} | {n}");
    if (sum(5, 7)) |s| io.print($"both {s} | ");
    io.println(if (sum(1, null) == null) "neither" else "");
}
