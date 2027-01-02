// 文件夹：列出来、删空的、连里面的一起删，哪个平台都行（WASI 上列不出、删不掉文件夹，错误又被 TempDir 吞了，
// 每跑一回留一个临时文件夹，2027-01-02）
// #output: a.txt false 2, sub true, 文件.txt false 6
// #output: inner.txt
// #output: not empty: true
// #output: gone: false
// #output: no folder: not_found, a file: not_dir
import std.core.mem;
import std.heap;
import std.io;

pub fn main() !void {
    const fs = io.blocking();
    var arena = mem.Arena.init(heap.gpa());
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = try io.TempDir.create(a, "tree");
    defer tmp.deinit();
    const top = tmp.file(a, "top");
    try fs.make_path(io.path.join(a, top, "sub"));
    try io.write_file(fs, io.path.join(a, top, "a.txt"), "hi");
    try io.write_file(fs, io.path.join(a, top, "文件.txt"), "内容");
    try io.write_file(fs, io.path.join(a, top, "sub", "inner.txt"), "x");
    const all = try fs.read_dir(a, top);
    all.sort_by(|x, y| => x.name.compare(y.name) < 0);
    for x, i in all, [0..) {
        const st = try fs.stat(io.path.join(a, top, x.name));
        io.print($"{if (i == 0) "" else ", "}{x.name} {x.is_dir}{if (x.is_dir) $"" else $" {st.size}"}");
    }
    io.println("");
    for x in try fs.read_dir(a, io.path.join(a, top, "sub")) { io.println(x.name); }
    const kept = if (fs.delete(top)) |_| false else |_| true; // 里面有东西的不能这么删
    io.println($"not empty: {kept and io.exists(fs, top)}");
    try fs.delete_tree(a, top);
    io.println($"gone: {io.exists(fs, top)}");
    const none = if (fs.read_dir(a, top)) |_| "listed" else |e| #error_name(e);
    const file = tmp.file(a, "f");
    try io.write_file(fs, file, "");
    const plain = if (fs.read_dir(a, file)) |_| "listed" else |e| #error_name(e);
    io.println($"no folder: {none}, a file: {plain}");
}
