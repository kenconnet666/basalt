// 条件里捕获到的东西归这里放，没放的给 S106（以前只管 const x = jobs.pop_front() ?? return;，2027-01-01）；迭代器、查找给的不算
import std.core.mem;
import std.core.collections.{Deque, List};

const Lock = struct { held: bool, pub fn deinit(self: *const Lock) void { _ = self; } };
const Door = struct {
    n: u32 = 3,
    fn take(self: *Door) !?Lock { if (self.n > 9) return error.broken; self.n -= 1; return if (self.n == 0) null else .{ .held = true }; }
    fn next(self: *Door) ?Lock { self.n -= 1; return if (self.n == 0) null else .{ .held = true }; }
};

fn drain(jobs: *Deque(List(u32)), all: *List(List(u32))) void {
    while (jobs.pop_front()) |x| { _ = x.items.len; } // #error(S106): it's yours now, 'var own = x;' and 'defer own.deinit(…);'
    while (jobs.pop_front()) |x| { var own = x; defer own.deinit(); _ = own.items.len; }
    while (jobs.pop_front()) |x| all.push(x);
    if (jobs.front()) |x| { _ = x.items.len; }
}

fn enter(door: *Door) !void {
    while (try door.take()) |l| { _ = l.held; } // #error(S106): call 'l.deinit(…)' on every exit
    while (try door.take()) |l| { defer l.deinit(); _ = l.held; }
    while (door.next()) |l| { _ = l.held; } // 迭代器给的多半还归它管
    if (door.take()) |l| { _ = l != null; } else |_| {}
}

pub fn main() !void {
    const a = mem.c_allocator();
    var jobs: Deque(List(u32)) = .{};
    defer jobs.deinit(a);
    var all = List(List(u32)).init(a);
    defer all.deinit();
    drain(&jobs, &all);
    var door = Door{};
    try enter(&door);
}
