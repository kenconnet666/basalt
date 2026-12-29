// 2026-12-28 / 29 写书架程序、MCP 服务器时撞到的
import std.core.collections.{List};
import std.core.mem;
import std.io;

const Room = struct {
    bytes: [64]u8 align(16) = undefined, // #error(P001): the alignment goes in front: '@align(16) bytes: [64]u8'
};

pub fn main() !void {
    var line: [64]u8 align(64) = undefined; // #error(P001): the alignment goes in front: '@align(64) var line: [64]u8'
    line[0] = 1;
    _ = "/a/b/".trim_chars("/"); // #error(S012): 'trim'
    _ = "/a/b/".trim("/").trim_end("b");
    var out = List(u8).init(mem.c_allocator());
    defer out.deinit();
    try out.writer().print($"{line[0]}"); // List(u8) 直接当 Writer
    var words = List([]const u8).init(mem.c_allocator());
    defer words.deinit();
    io.println(out.items);
}
