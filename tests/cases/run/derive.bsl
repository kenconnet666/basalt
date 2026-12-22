// @derive（syntax.md 第 5.2 节）：按字段生成 operator== / hash / operator< / format；字段里的结构体用它自己的（也可以是 derive 的）；
// []const u8 比内容；枚举、bool 按整数比；手写了的用手写的；泛型类型的实例也能 derive
// #output: eq: true false true
// #output: hash: same diff
// #output: order: true false false true true
// #output: nested: true false same
// #output: hand: true
// #output: generic: true false
// #output: format: Named{ .name = "home", .at = Point{ .x = 1, .y = 2 }, .ok = true } Tag{ .c = .red, .n = 9 } Pair(u32){ .a = 1, .b = 2 }
// #output: arrays: true false true
// #output: optional: true false false true same diff
import std.io;

@derive(.eq, .hash)
const Maybe = struct { w: ?f32 = null, name: ?[]const u8 = null, at: ?Point = null }; // 可空的字段：都没有，或者都有而且一样

@derive(.eq, .hash, .order, .format)
const Point = struct { x: i32, y: i32 };

@derive(.eq, .hash, .format)
const Named = struct { name: []const u8, at: Point, ok: bool };

const Color = enum { red, green };

@derive(.eq, .order, .format)
const Tag = struct { c: Color, n: u8 };

@derive(.eq)
const Loose = struct {
    v: f32,

    pub fn operator==(a: Loose, b: Loose) bool { // 手写了：用这个，不生成
        return a.v - b.v < 0.5 and b.v - a.v < 0.5;
    }
};

@derive(.eq, .format)
const Pair(T: type) = struct { a: T, b: T };

// 数组字段逐个元素比（元素是结构体时用它的 ==）；字段的默认值里写负数的结构体字面量（编译期折成常量）
@derive(.eq)
const Curve = struct {
    pts: [3]Point = .{ Point{ .x = -1, .y = -2 }, Point{ .x = 0, .y = 0 }, Point{ .x = 3, .y = 4 } },
    lo: Point = .{ .x = -100, .y = -200 },
};

fn yes(b: bool) void {
    io.print(if (b) " true" else " false");
}

// 切片的字段：一样长、逐个元素一样
@derive(.eq, .hash)
const Path = struct { points: []const Point, names: []const []const u8 = &.{} };

fn paths() void {
    const p = [_]Point{ .{ .x = 1, .y = 2 }, .{ .x = 3, .y = 4 } };
    const q = [_]Point{ .{ .x = 1, .y = 2 }, .{ .x = 3, .y = 4 } };
    const a = Path{ .points = &p, .names = &.{ "a", "bc" } };
    if (a != Path{ .points = &q, .names = &.{ "a", "bc" } }) #panic("equal slices");
    if (a == Path{ .points = q[0..1], .names = a.names } or a == Path{ .points = &q, .names = &.{ "ab", "c" } }) #panic("different slices");
    if (a.hash() != (Path{ .points = &q, .names = &.{ "a", "bc" } }).hash()) #panic("same hash");
    if (a.hash() == (Path{ .points = &q, .names = &.{ "ab", "c" } }).hash()) #panic("different hash");
}

pub fn main() void {
    paths();
    const p = Point{ .x = 1, .y = 2 };
    const q = Point{ .x = 1, .y = 3 };
    io.print("eq:");
    yes(p == p);
    yes(p == q);
    yes(p != q);
    io.println("");

    io.print("hash: ");
    const p2 = Point{ .x = 1, .y = 2 };
    io.print(if (#hash(p) == #hash(p2)) "same" else "diff");
    io.print(" ");
    io.print(if (#hash(p) == #hash(q)) "same" else "diff");
    io.println("");

    io.print("order:");
    yes(p < q);
    yes(q < p);
    yes(p < p);
    yes(p <= p);
    yes(Tag{ .c = .red, .n = 9 } < Tag{ .c = .green, .n = 1 });
    io.println("");

    const a = Named{ .name = "home", .at = p, .ok = true };
    const b = Named{ .name = "home", .at = p2, .ok = true };
    const c = Named{ .name = "work", .at = p, .ok = true };
    io.print("nested:");
    yes(a == b);
    yes(a == c);
    io.print(if (a.hash() == b.hash()) " same" else " diff");
    io.println("");

    io.print("hand:");
    yes(Loose{ .v = 1.0 } == Loose{ .v = 1.2 });
    io.println("");

    const x: Pair(u32) = .{ .a = 1, .b = 2 };
    const y: Pair(u32) = .{ .a = 1, .b = 3 };
    io.print("generic:");
    yes(x == x);
    yes(x == y);
    io.println("");
    io.println($"format: {a} {Tag{ .c = .red, .n = 9 }} {x}");
    const c1 = Curve{};
    var c2 = Curve{};
    io.print("arrays:");
    yes(c1 == c2);
    c2.pts[2].y = 5;
    yes(c1 == c2);
    yes(c1.lo.y == -200);
    io.println("");

    const m = Maybe{ .w = 1, .at = .{ .x = 1, .y = 2 } };
    io.print("optional:");
    yes(Maybe{} == Maybe{});
    yes(m == Maybe{});
    yes(m == Maybe{ .w = 1, .name = "a", .at = m.at });
    yes(m == Maybe{ .w = 1, .at = .{ .x = 1, .y = 2 } });
    io.print(if (m.hash() == (Maybe{ .w = 1, .at = .{ .x = 1, .y = 2 } }).hash()) " same" else " diff");
    io.println(if (m.hash() == (Maybe{}).hash()) " same" else " diff");
}
