// ?void：只有“有没有”（同 Zig）——HashMap(K, void) 的 remove / get、泛型里的 ?T 碰上 void
// #release
// #output: true false 1
// #output: has none
// #output: 2 false true
// #output: some null
import std.core.collections.{HashMap};
import std.core.testing;
import std.io;

fn found(T: type, v: T, ok: bool) ?T { return if (ok) v else null; }

const Slot = struct { name: []const u8, done: ?void = null, n: u32 = 7 };

fn mark(s: *Slot) void { s.done = .{}; }

fn say(x: ?void) []const u8 { return if (x == null) "none" else "has"; }

pub fn main() void {
    const a = testing.allocator();
    var seen: HashMap([]const u8, void) = .{};
    defer seen.deinit(a);
    seen.put(a, "x", .{});
    seen.put(a, "y", .{});
    const first = seen.remove("x");
    const again = seen.remove("x");
    io.println($"{first != null} {again != null} {seen.count}");
    io.println($"{say(found(void, .{}, true))} {say(found(void, .{}, false))}");
    var s = Slot{ .name = "s" };
    var n: u32 = 0;
    if (s.done == null) n += 1;
    mark(&s);
    if (s.done) |_| { n += 1; }
    io.println($"{n} {s.done == null} {s.n == 7}");
    if (seen.get("y")) |_| io.print("some ") else io.print("null ");
    if (seen.get("x")) |_| io.println("some") else io.println("null");
}
