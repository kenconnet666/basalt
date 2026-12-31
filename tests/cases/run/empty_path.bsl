// #test
// #not: wasm32（没有文件系统的当前目录）
// 空的路径（path.parent("a.txt") 给的）：读文件夹的当成当前目录，删的不认
import std.core.mem;
import std.core.testing;
import std.io;
import std.io.path;

test "空路径：read_dir、make_path、监视是当前目录；delete_tree、delete 报错；exists 是没有" {
    var arena = mem.Arena.init(testing.allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const fs = io.blocking();
    const here = path.parent("a.txt");
    try #expect(here.len == 0 and !io.exists(fs, here));
    try fs.make_path(here);
    const x = try fs.read_dir(a, here);
    const y = try fs.read_dir(a, ".");
    try #expect(x.len == y.len);
    try #expect_error(error.invalid_path, fs.delete_tree(a, here));
    try #expect_error(error.invalid_path, fs.delete(here));
    var w = try io.Watcher.init(fs, testing.allocator(), here);
    w.deinit(fs);
}
