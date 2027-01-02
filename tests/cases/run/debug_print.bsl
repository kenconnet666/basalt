// {v:?}：什么值都能打印，照字面量的样子
// #output: P{ .x = 3, .y = 1.5, .name = "ab" } Empty{} U{ .p = P{ .x = 3, .y = 1.5, .name = "ab" } } U{ .none }
// #output: [1, 2] [1] null 7 .{ 1, "x" } .{ .k = .green, .w = 2 }
// #output: .red true 5 -3 97 1267650600228229401496703205376 2.5 1.25 u8
// #output: "quote \" back \\ line\n tab\t \x01 中文 \xff"
// #output: error.not_found 2 error.odd
// #output: Bits{ .a = 5, .on = true, .rest = 0 } Pair(i32, bool){ .a = 1, .b = false }
// #output: [1, 2, 3] fn
// #output: Node{ .v = 1, .kids = [Node{ .v = 2, .kids = [], .up = null }, Node{ .v = 3, .kids = [Node{ .v = 4, .kids = [], .up = null }], .up = null }], .up = null }
// #output: [P{ .x = 3, .y = 1.5, .name = "ab" }, P{ .x = 4, .y = 1.5, .name = "" }] {"one": 1} [9]
// #output: 2026-12-22
// #output: ["a", 7]
// #output: 0x
import std.io;
import std.core.fmt;
import std.core.collections.{List, HashMap, Deque};
import std.core.mem;
import std.core.time;

const P = struct { x: i32, y: f32 = 1.5, name: []const u8 = "ab" };
const Empty = struct {};
const U = union(enum) { none, n: i32, p: P };
const E = enum { red, green };
const Bits = packed struct(u8) { a: u3 = 5, on: bool = true, rest: u4 = 0 };
const Node = struct { v: i32, kids: []const Node = &.{}, up: ?*const Node = null };
fn Pair(A: type, B: type) type { return struct { a: A, b: B }; }

fn half(n: i32) !i32 {
    if (n % 2 != 0) return error.odd;
    return n / 2;
}

pub fn main() !void {
    var gpa = mem.Arena.init(mem.c_allocator());
    defer gpa.deinit();
    const a = gpa.allocator();
    const p = P{ .x = 3 };
    const u: U = .{ .p = p };
    const none: U = .none;
    io.println($"{p:?} {Empty{}:?} {u:?} {none:?}");
    const xs = [_]i32{ 1, 2 };
    const o: ?P = null;
    const some: ?i32 = 7;
    const t = .{ 1 as i32, "x" };
    io.println($"{xs:?} {xs[0..1]:?} {o:?} {some:?} {t:?} {.{ .k = E.green, .w = 2.0 as f64 }:?}");
    io.println($"{E.red:?} {true:?} {5:?} {-3 as i8:?} {'a':?} {1 as u128 << 100:?} {2.5:?} {1.25 as d64:?} {u8:?}");
    io.println($"{"quote \" back \\ line\n tab\t \x01 中文 \xff":?}");
    const e: anyerror = error.not_found;
    io.println($"{e:?} {half(4):?} {half(3):?}");
    io.println($"{Bits{}:?} {Pair(i32, bool){ .a = 1, .b = false }:?}");
    const v: #Vector(3, f32) = .{ 1, 2, 3 };
    io.println($"{v:?} {half:?}");
    const tree = Node{ .v = 1, .kids = &.{ .{ .v = 2 }, .{ .v = 3, .kids = &.{.{ .v = 4 }} } } };
    io.println($"{tree:?}");
    var list = List(P).init(a);
    defer list.deinit();
    list.push(p);
    list.push(.{ .x = 4, .name = "" });
    var map = HashMap([]const u8, i32){};
    defer map.deinit(a);
    map.put(a, "one", 1);
    var queue = Deque(u8){};
    defer queue.deinit(a);
    queue.push_back(a, 9);
    io.println($"{list:?} {map:?} {queue:?}");
    io.println($"{time.Date{ .year = 2026, .month = 12, .day = 22 }:?}");
    const either = [_]([]const u8 | i32){ "a", 7 }; // 没名字的联合：里面的值
    io.println($"{either:?}");
    const ptr: *const P = &p;
    var buf: [64]u8 = undefined;
    const at = try fmt.buf_print(&buf, $"{ptr:?}");
    io.println($"{at[0..2]}");
}
