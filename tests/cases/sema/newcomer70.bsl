// 照新手的写法写一个键值存储撞出来的提示（2026-12-30）：说清这里怎么写
import std.core.hash.{crc32};
import std.core.time;
import std.io;

const Args = union(enum) { get: struct { db: []const u8, key: []const u8 }, list: struct { db: []const u8 } };

fn path(args: Args) []const u8 {
    return switch (args) { inline else => |x| x.db }; // #error(P001): there's no 'inline' on a prong: 'else => |x| …' is worked out for each alternative on its own as it is
}

fn check(bytes: []const u8, n: u32) u32 {
    var c = crc32.init(); // #error(S012): 'crc32' is a function, not a type: it's called at once, 'crc32(…)'; next to it is 'crc32_update'
    _ = &c;
    const raw = #as_bytes(&n); // #error(S001): unknown builtin '#as_bytes': it's a function, 'mem.as_bytes(…)' (import std.core.mem)
    _ = raw;
    return crc32(bytes);
}

fn stamp() i64 {
    const t = time.DateTime.now_utc().unix_ms(); // #error(S012): DateTime has no method 'unix_ms'; did you mean 'to_unix_ms'?
    _ = t;
    return time.now_ms(); // #error(S012): 'unix_ms'
}

// 协程之间交东西的是 io.Queue，不是线程用的那个 Channel；组里的函数要结果的用 io.future
fn work(jobs: *io.Channel(u32)) void { // #error(S012): 'Queue'
    _ = jobs;
}

fn count(n: u32) !u32 { return n; }

fn together(fs: io.Io, g: *io.Group) !void {
    try g.spawn(count, .{3}); // #error(S029): io.Group.spawn: the function must return void or !void (for a result use io.future)
    try fs.sleep(.{});
}
