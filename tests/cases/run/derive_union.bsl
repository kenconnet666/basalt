// 带标签的联合的 @derive(.eq, .hash)（syntax.md 第 5.2 节）：标签一样、这一支的内容一样；能当字段、当哈希表的键
// #output: true false false true
// #output: true false true false
// #output: true true false
// #output: 2 7 one
import std.io;
import std.core.collections.{HashMap};
import std.core.mem;

@derive(.eq, .hash)
const Point = struct { x: i32, y: i32 };

@derive(.eq, .hash)
const Shape = union(enum) {
    none,
    circle: f32,
    label: []const u8,
    at: Point,
};

const Level = enum(u8) { low = 3, high = 9 };

@derive(.eq, .hash)
const Mark = union(Level) { low: ?u32, high };

@derive(.eq, .hash)
const Row = struct { shape: Shape, mark: Mark };

pub fn main() void {
    const a = mem.c_allocator();
    var word = [_]u8{ 'o', 'n', 'e' };
    const x = Shape{ .label = &word };
    io.println($"{x == Shape{ .label = "one" }} {x == Shape{ .label = "two" }} {x == .none} {Shape.none == .none}");
    const p = Shape{ .at = .{ .x = 1, .y = 2 } };
    io.println($"{p == Shape{ .at = .{ .x = 1, .y = 2 } }} {p == Shape{ .at = .{ .x = 1, .y = 3 } }} {p != Shape{ .circle = 1 }} {p != p}");
    const r = Row{ .shape = x, .mark = .{ .low = 4 } };
    const same = Row{ .shape = .{ .label = "one" }, .mark = .{ .low = 4 } };
    const other = Row{ .shape = x, .mark = .high };
    io.println($"{r == same} {#hash(r) == #hash(same)} {r == other or #hash(r) == #hash(other)}");
    var m: HashMap(Shape, u32) = .{};
    defer m.deinit(a);
    m.put(a, x, 5);
    m.put(a, .none, 1);
    m.put(a, .{ .label = "one" }, 7);
    io.println($"{m.len()} {m.get(x).!} {x.label}");
}
