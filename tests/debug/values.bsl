// 调试信息测试用（tests/debug/debug.py 的 native）：自己的调试器怎么读各种值——指针、可空、错误、枚举、位域、切片、
// 带标签的联合，以及泛型函数按名字下断点。按这里的行号下断点，改动要同步改那边
import std.io;
import std.core.mem;
import std.core.collections.{List, HashMap};

const Color = enum { red, green, blue };
const Flags = packed struct(u8) { a: bool = false, b: bool = false, n: u6 = 0 };
const Shape = union(enum) { circle: f32, rect: struct { w: f32, h: f32 }, none };
const Node = struct { name: []const u8, next: ?*Node = null, color: Color = .green, weight: f64 = 1.5 };

var counter: u32 = 3;

fn check(n: i32) !i32 {
    if (n > 10) return error.too_big;
    return n * 2;
}

fn done(n: i32) !void {
    if (n < 0) return error.negative;
}

fn twice(x: $T) T {
    return x + x;
}

fn visit(node: *Node, shape: Shape, color: Color, maybe: ?i32, none: ?i32, flags: Flags, nums: []const i32) usize {
    const bad = check(20);
    const good = check(4);
    const fine = done(1);
    const wrong = done(-1);
    var seen: usize = node.name.len;
    if (node.next) |nx| seen += nx.name.len;
    if (shape == .rect) seen += 1;
    if (flags.b) seen += flags.n as usize;
    counter += 1;
    seen += (color as u32) as usize + (maybe ?? 0) as usize + (none ?? 0) as usize + nums.len; // 第 37 行：断点
    _ = bad catch 0;
    _ = good catch 0;
    fine catch {};
    wrong catch {};
    return seen;
}

fn tint(node: *Node) u32 {
    return node.color as u32;
}

fn shade(node: *Node) u32 {
    return node.color as u32 + 10;
}

fn dim(node: *Node) u32 {
    return node.color as u32 + 20;
}

const Hook = struct { run: *fn (*Node) u32, label: []const u8 };

// 函数指针：调试器显示成地址加它指的函数名
fn apply(f: *fn (*Node) u32, spare: ?*fn (*Node) u32, hook: Hook, node: *Node) u32 {
    const other = spare ?? f;
    return f(node) + other(node) + hook.run(node);
}

pub fn main() void {
    const a = mem.c_allocator();
    var tail = Node{ .name = "tail", .color = .blue };
    var head = Node{ .name = "head", .next = &tail };
    var nums = List(i32).init(a);
    defer nums.deinit();
    nums.push(4);
    nums.push(5);
    const grid = [2][3]u8{ .{ 1, 2, 3 }, .{ 4, 5, 6 } };
    const n = visit(&head, .{ .rect = .{ .w = 2, .h = 3 } }, .blue, 9, null, .{ .b = true, .n = 5 }, nums.items);
    const tints = tint(&tail) + tint(&head) + tint(&tail); // 条件断点按名字、按颜色各挑一次
    const shades = apply(shade, dim, .{ .run = shade, .label = "h" }, &tail);
    io.println($"{n} {twice(21 as i32)} {twice(1.5 as f64)} {grid[1][2]} {tints} {shades} {area(.{ .rect = .{ .w = 2, .h = 3 } })} {boosted(4)} {tally(nums.items)} {lookup(a)}");
}

// switch 的分支捕获：断点下在分支那一行（写着 q 的那行）时 q 已经有值了
fn area(shape: Shape) f32 {
    return switch (shape) {
        .circle => |r| r * r * 3,
        .rect => |q| q.w * q.h,
        .none => 0,
    };
}

// 闭包：调试器里能调它（p scaled(2)）——它带着的上下文（k）当第一个参数传
fn boosted(k: f32) f32 {
    const scaled = |x: f32| => x * k;
    return scaled(3) + 0;
}

// 收只读切片的函数：调试器里拿能改的切片（main 里的 nums.items）调它——只差一个 const，照搬两半
fn tally(xs: []const i32) i32 {
    var sum: i32 = 0;
    for x in xs { sum += x; }
    return sum;
}

// 哈希表按键取（ages["tail"]、ids[7]）、List 直接取第几个（names[1]）、下标是算式（names[at - 1]）：断点下在 return 那一行。
// get、contains 这里没人调，调试器自己找（同 .len()）
fn lookup(a: mem.Allocator) u32 {
    var ages: HashMap([]const u8, u32) = .{};
    defer ages.deinit(a);
    _ = ages.put(a, "head", 31);
    _ = ages.put(a, "tail", 47);
    var ids: HashMap(u32, []const u8) = .{};
    defer ids.deinit(a);
    _ = ids.put(a, 7, "seven");
    var names = List([]const u8).init(a);
    defer names.deinit();
    names.push("head");
    names.push("tail");
    const at: usize = 1;
    return ages.count as u32 + ids.count as u32 + names.items.len as u32 + at as u32; // 第 117 行：断点
}
