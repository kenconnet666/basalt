// 新手写的小程序撞出来的（2026-12-28，日志统计）：捕获、解构拿到的是拷贝，说清怎么改到原来那份；重复几遍的列表
import std.heap;
import std.core.collections.{HashMap, List};

const Stats = struct {
    count: u32 = 0,
    fn add(self: *Stats) void { self.count += 1; }
};

pub fn main() void {
    const a = heap.gpa();
    var m: HashMap(u32, Stats) = .{};
    defer m.deinit(a);
    for .{ .key = k, .value = s } in m { _ = k; s.add(); } // #error(S009): 'add' changes self (takes *Stats), and 's' is a copy the pattern took out: take a pointer, '.value = *s'
    for .{ .key = k, .value = *s } in m { _ = k; s.add(); }
    if (m.get(1)) |v| v.add(); // #error(S009): and 'v' is a copy the capture took out: capture a pointer, '|*v|' (from a call: the one that gives a pointer, 'm.get_ptr(k)'
    if (m.get_ptr(1)) |v| v.add();
    var one: ?Stats = .{};
    if (one) |v| v.count = 3; // #error(S009): this can't be changed: 'v' is a copy the capture took out
    if (one) |*v| v.count = 3;
    var hours: [24]u32 = [0] ** 24; // #error(S018): nothing repeats a list here: 24 times the same value is '#splat([24]T, 0)' ('#zero([24]T)' for zeros)
    var days: [7]u32 = [1] * 7; // #error(S018): nothing repeats a list here: 7 times the same value is '#splat([7]T, 1)'
    var l: List(u32) = .empty; // #error(S012): List(u32) has no 'empty': an empty one is '.init(a)'
    var h: HashMap(u32, u32) = .empty; // #error(S012): HashMap(u32, u32) has no 'empty': an empty one is '.{}'
    _ = .{ &l, &h };
    const text = a.print("{}", 3); // #error(S012): an Allocator only gives memory: text made in it is 'fmt.alloc_print(a, $"…{x}…")' (import std.core.fmt)
    _ = text;
    hours[0] = 1;
    days[0] = 1;
}
