// 照直觉写文件、缓存、键值库的小程序时撞到的（2026-12-27）：标准库的包名、少写了元素类型、洞里转义了的引号
import std.os; // #error(S004): unknown standard package 'std.os': arguments, environment variables, exit codes and child processes are in 'std.io.process'
import std.strings; // #error(S004): text is '[]const u8' and has its methods with no import
import std.option; // #error(S004): there's nothing to import: a value that may be missing is '?T'
import std.toml; // #error(S004): the standard library has no module for it
import std.io;
import std.heap;
import std.crypto;
import std.core.mem;
import std.core.collections.{HashMap};

pub fn main() !void {
    const a = heap.gpa();
    const xs = [_]u32{ 1, 2, 3 };
    const copy = mem.dupe(a, &xs); // #error(S010): 'T' is the type of an element, write it after the allocator: '(a, u32, …)'
    const buf = mem.alloc(a, 100); // #error(S010): write it after the allocator: '(a, T, …)'
    const text = mem.dupe(a, "hi"); // #error(S010): '(a, u8, …)'
    const sum = crypto.sha256(text); // #error(S012): the digest in one call is 'crypto.Sha256.hash(data)'
    var ages: HashMap([]const u8, u32) = .{};
    io.println($"{ages.get(\"ada\")}"); // #error(L001): a quote inside '{…}' is written plainly, without the '\': the hole is ordinary code
    const n = try "12".parse_int(u32); // #error(S012): write 'fmt.parse_int(u32, "12")'
    const f = try io.File.open(io.blocking(), "x", .{});
    try f.fsync(io.blocking()); // #error(S012): File has no method 'fsync'; did you mean 'sync'?
}
