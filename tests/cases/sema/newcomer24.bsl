// 照别的语言的习惯写数组、成对的数据、分配器撞到的
import std.io;
import std.mem; // #error(S004): import 'std.core.mem'
import std.core.collections.{HashMap, List};
import std.core.mem as memory;

const w = 4;

const Node = struct { value: i32 };

fn total(items: []i32) i32 {
    var sum: i32 = 0;
    for x in items { sum += x; }
    return sum;
}

fn filled() void {
    var seen = [false; 100]; // #error(P001): '#splat(x)'
    var grid = [[0; w]; 3]; // #error(P001): '#splat(x)'
    const line: [8]u8 = ['-'; 8]; // #error(P001): '#splat(x)'
    seen[3] = true;
    grid[1][2] = 7;
    _ = line;
    _ = .{ seen, grid };
}

fn pairs() void {
    for a, b in [[1, 2], [2, 3]] { io.println($"{a} {b}"); } // #error(P001): an array is written with its type in front
    for (y, x) in [(1, 2), (2, 3)] { io.println($"{y} {x}"); } // #error(P001): 'for .{ y, x } in …'
}

fn apart() void {
    for a, b in [_][2]i32{ .{ 1, 2 }, .{ 2, 3 } } { io.println($"{a} {b}"); } // #error(S010): taken apart with '.{ … }': 'for .{ a, b } in …'
    for .{ a, b } in [_][2]i32{ .{ 1, 2 }, .{ 2, 3 } } { io.println($"{a} {b}"); }
}

fn memory_ways() void {
    const a = memory.default_allocator(); // #error(S012): 'mem.c_allocator()'
    _ = a;
    const c = memory.c_allocator();
    const n = memory.new(c, Node{ .value = 1 });
    memory.free(c, n); // #error(S002): goes back with 'mem.destroy(a, p)'
}

fn slices() void {
    const fixed = [_]i32{ 1, 2, 3 };
    _ = total(&fixed); // #error(S002): the array is const
}

const Entry = struct { word: []const u8, count: u32 = 0 };

const Config = struct {
    hosts: []const []const u8 = [], // #error(P001): an empty array or slice is '&.{}' here
};

fn counted(a: memory.Allocator) void {
    var counts = HashMap([]const u8, u32){};
    defer counts.deinit(a);
    counts.put(a, "x", counts.get("x") ?? 0 + 1); // #error(S120): '??' binds looser than '+', so this is '… ?? (0 + …)'
    counts.put(a, "x", (counts.get("x") ?? 0) + 1);
    counts.put(a, "x", counts.get("x") ?? (0 + 1));
    counts.put(a, "x", counts.get("x") ?? 3 + 1); // 不报：默认值就是要算的
}

fn listed(a: memory.Allocator) void {
    var arena = memory.ArenaAllocator.init(a); // #error(S012): an arena is 'mem.Arena'
    _ = arena;
    var xs = List(Entry).init(a);
    defer xs.deinit();
    _ = xs[0..1]; // #error(S002): its elements are in '.items', a slice
    xs.items.sort_by(|e| => e.count); // #error(S010): '|x, y| => x.count < y.count'
    var some = xs.items;
    some += Entry{ .word = "y" }; // #error(S002): a list that grows is 'List(T)'
    _ = "  x.".trim_matches("."); // #error(S012): 'trim'
}

fn block() void {
    io.println("""several"""); // #error(L004): in front of each one
}
