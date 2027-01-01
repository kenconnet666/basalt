// 能 for 走一遍的都能接流水线（2027-01-01）：切片直接给，数组、容器给地址；for 的头里能写空的字面量；count_where 切片、流水线、分组同名
// #output: 6 6 6 6 6 30 123 3 | 2 2 2
import std.core.collections.{Deque, HashMap, Set};
import std.core.mem;
import std.core.seq;
import std.io;

const Count = struct {
    at: u32 = 0,
    pub fn next(self: *Count) ?u32 { if (self.at == 3) return null; self.at += 1; return self.at; }
};
const Made = struct { pub fn iter(self: *const Made) Count { _ = self; return .{}; } };

pub fn main() void {
    var arena = mem.Arena.init(mem.c_allocator());
    defer arena.deinit();
    const a = arena.allocator();
    const xs = [_]u32{ 1, 2, 3 };
    const s: []const u32 = &xs;
    var set: Set(u32) = .{};
    var q: Deque(u32) = .{};
    var m: HashMap(u32, u32) = .{};
    for x in xs { set.put(a, x); q.push_back(a, x); m.put(a, x, x * 10); }
    io.print($"{seq.of(s).sum()} {seq.of(&xs).sum()} {seq.of(&set).sum()} {seq.of(&q).sum()} {seq.of(&Made{}).sum()} ");
    io.print($"{seq.of(&m).map(|e| => e.value).filter(|v| => v > 10).max() ?? 0} ");
    for x, i in Count{}, [0..) { if (i < 3) io.print($"{x}"); }
    for _ in Count{} {}
    var n: u32 = 0;
    for _ in Made{}.iter() { n += 1; }
    const odd: Fn(u32) bool = |x| => x % 2 == 1;
    const groups = seq.of(s).group_by(a, |_| => 0 as u8).first().!;
    io.println($" {n} | {s.count_where(odd)} {seq.of(s).count_where(odd)} {groups.count_where(odd)}");
}
