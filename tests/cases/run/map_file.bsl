// 文件映射进内存（io.MappedFile）：一整个当一段内存用；空的、关了 File 以后、模拟的 Io 上（没有映射，读进来的）；没有的文件报错
// #test
// #output: 3 passed, 0 failed
// #not: wasm32（临时文件夹）
import std.io;
import std.core.mem;
import std.core.testing;

fn same(fs: io.Io, path: []const u8, want: []const u8) !void {
    var m = try io.MappedFile.open(fs, path);
    defer m.deinit();
    try #expect(m.mapped and m.bytes.eql(want) and m.bytes[^1] == want[^1]);
}

test "读到的和写的一样；File 关了还在；空文件是空的" {
    const a = testing.allocator();
    const fs = io.blocking();
    var tmp = try io.TempDir.create(a, "basalt-map");
    defer tmp.deinit();
    const path = tmp.file(a, "words");
    defer mem.free(a, path);
    const big = mem.alloc(a, u8, 300_001);
    defer mem.free(a, big);
    for *b, i in big, [0 as usize..) { b.* = #trunc(u8, i *% 31); }
    try io.write_file(fs, path, big);
    try same(fs, path, big);
    try io.write_file(fs, path, ""); // 放掉以后能改它（Windows 上映射着的截不短）
    var e = try io.MappedFile.open(fs, path);
    defer e.deinit();
    try #expect(e.bytes.len == 0);
}

test "没有的文件" {
    try #expect_error(error.not_found, io.MappedFile.open(io.blocking(), "no/such/file"));
}

fn inside(fs: io.Io) !void {
    try io.write_file(fs, "a.txt", "hello");
    var m = try io.MappedFile.open(fs, "a.txt");
    defer m.deinit();
    try #expect(m.bytes == "hello" and !m.mapped);
}

test "模拟的 Io：读进来的，写法一样" {
    var sim = io.SimIo.init(testing.allocator(), .{});
    defer sim.deinit();
    try sim.run(inside, .{sim.io()});
}
