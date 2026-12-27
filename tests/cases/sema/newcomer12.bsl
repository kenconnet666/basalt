// 照新手的写法撞（2026-12-26，小工具）：枚举比大小、{x:.3f}、std.net.tls
import std.net.tls; // #error(S004): unknown standard package 'std.net': 'tls' is a package of its own, import 'std.tls'
import std.io;
import std.http;
import std.core.mem;
import std.core.collections.{HashMap};

const Level = enum { debug, info, warn };

pub fn main() void {
    const level = Level.warn;
    const least = Level.info;
    if (level < least) return; // #error(S002): an enum's members have no order of their own; compare their numbers, 'level as i32 < least as i32'
    const avg: f64 = 2.5;
    io.println($"{avg:.3f}"); // #error(S002): there's no letter for the type here, the value's own type decides: ':.3'
    io.println($"{avg:8.2f}"); // #error(S002): the value's own type decides: ':8.2'
    io.println($"{level as i32:3d}"); // #error(S002): the value's own type decides: ':3'
    const a = mem.c_allocator();
    var m: HashMap([]const u8, u32) = .{};
    defer m.deinit(a);
    const xs = m.to_list(a); // #error(S012): 'm.to_slice(a)' copies the entries into a slice, to sort or hand over
    const page = http.get(a, "http://x.test/"); // #error(S012): requests go through a client
    const ns = [_]i32{ 3, 1, 2 };
    if (ns.any(|n| => n > 2)) return; // #error(S012): 'seq.items(xs).any(|x| => …)'
    const top = ns.max_by(|n| => n); // #error(S012): 'seq.items(xs).max_by(|x| => key)'
    var ps = [_]i32{ 1, 2 };
    for *p in &ps { p = 5; } // #error(S009): 'p' points at the loop's item: write 'p.* = …' to change it
}
