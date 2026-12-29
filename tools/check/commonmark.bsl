//*
拿 CommonMark 官方的例子对 std.markdown：每条写成 HTML 和它的一样不一样。例子在规范里（CC BY-SA，不放进这个仓库）：

    git clone https://github.com/commonmark/commonmark-spec ../refs/commonmark-spec
    basalt run tools/check/commonmark.bsl -- ../refs/commonmark-spec/spec.txt [第几条]

也认 cmark-gfm 的 test/spec.txt、extensions.txt：例子后面标着扩展名字的、文件名里有 extensions 的开着 github 跑。
*//
import std.core.collections.{List};
import std.core.fmt;
import std.core.mem;
import std.io;
import std.io.process;
import std.markdown;

pub fn main() !u8 {
    const a = mem.c_allocator();
    var args = try process.args(a);
    defer args.deinit(a);
    if (args.list.len < 2) {
        io.eprintln("usage: basalt run tools/check/commonmark.bsl -- spec.txt [example]");
        return 2;
    }
    const only = if (args.list.len > 2) try fmt.parse_int(u32, args.list[2], 10) else 0 as u32;
    const file = try io.read_file(io.blocking(), a, args.list[1]);
    defer mem.free(a, file);
    const text = file.replace(a, "\r\n", "\n"); // Windows 上 git 检出的
    defer mem.free(a, text);
    const fence = "````````````````````````````````";
    var rest = text as []const u8;
    var n: u32 = 0;
    var bad: u32 = 0;
    while (rest.index_of($"{fence} example")) |i| {
        rest = rest[i + fence.len + 8 ..];
        const head = rest[0..rest.index_of("\n").!];
        rest = rest[head.len + 1 ..];
        const end = rest.index_of(fence).!;
        const parts = rest[0..end].split_once("\n.\n") ?? rest[0..end].split_once(".\n").!;
        rest = rest[end + fence.len ..];
        n += 1;
        if (only != 0 and n != only) continue;
        const md = parts.head.replace(a, "→", "\t");
        defer mem.free(a, md);
        const want = parts.tail.replace(a, "→", "\t");
        defer mem.free(a, want);
        var doc = markdown.parse(a, md, .{ .github = head.trim().len != 0 or args.list[1].contains("extensions") });
        defer doc.deinit();
        var got = List(u8).init(a);
        defer got.deinit();
        try doc.to_html(got.writer(), .{ .unsafe = true });
        if (got.items == want) continue;
        bad += 1;
        if (bad <= 12 or only != 0) io.println($"---- {n}\n{md:?}\nwant {want:?}\ngot  {got.items:?}");
    }
    io.println($"{n - bad} of {n} match");
    return if (bad == 0) 0 else 1;
}
