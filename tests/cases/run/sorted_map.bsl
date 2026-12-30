// #output: ada:36 bob:7 cy:5 | 10=a 20=b 30=c | 30 20 | 20 30 -- | {1: "x"} [3, 5]
// #release
// 照键排好的表：for k, v 直接拆开，一段、倒着走，最近的一项，打印（2026-12-30）
import std.core.collections.{SortedMap, SortedSet};
import std.core.mem;
import std.io;

pub fn main() void {
    const a = mem.c_allocator();
    var ages: SortedMap([]const u8, u32) = .{};
    defer ages.deinit(a);
    for w in ([_][]const u8{ "cy", "bob", "ada" }) { ages.get_or_put(a, w, 0).* += w.len as u32; }
    ages.put(a, "ada", 35);
    for name, *n in ages {
        if (name == "ada") n.* += 1 else if (name == "bob") n.* += 4 else n.* += 3;
        io.print($"{name}:{n.*} ");
    }
    io.print("|");
    var m: SortedMap(u32, u8) = .{};
    defer m.deinit(a);
    for i in [0 as u32 .. 26) { m.put(a, i * 10 + 10, 'a' + i as u8); }
    for k, v in m.range(null, 40) { io.print($" {k}={v:c}"); }
    io.print(" |");
    for k, _ in m.range(15, 35).backward() { io.print($" {k}"); }
    io.print($" | {m.at_or_before(29).!.key} {m.at_or_after(21).!.key} {if (m.after(260) == null and m.before(10) == null) "--" else "?"} | ");
    var one: SortedMap(u32, []const u8) = .{};
    defer one.deinit(a);
    one.put(a, 1, "x");
    var s: SortedSet(u8) = .{};
    defer s.deinit(a);
    _ = s.put(a, 5);
    _ = s.put(a, 3);
    io.println($"{one:?} {s:?}");
}
