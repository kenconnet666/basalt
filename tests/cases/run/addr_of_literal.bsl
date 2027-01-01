// #output: green true true 42 1.5 green 0
// #output: [.red, .green] [.green] null 7 [.red] 9
// #output: true true true false true true
// &.名字、&null、&1 交给 *const T：指着一份只读的常量（2026-12-31；&.{ … } 一直能写）
import std.io;

const Kind = enum { red, green };
const V = union(enum) { a: i32, none };

fn name(p: *const Kind) []const u8 { return #tag_name(p.*); }
fn empty(p: *const V) bool { return p.* is .none; }
fn nothing(p: *const ?i32) bool { return p.* == null; }
fn next(p: *const i64) i64 { return p.* + 1; }
fn maybe(p: ?*const f32) f32 { return if (p) |x| x.* else 0; }

const fixed: *const Kind = &.green;

// 写了类型的也是：都是常量就活得和程序一样长，能返回、能塞进字段（2027-01-01）
const Item = struct { tags: ?[]const Kind = null, n: u32 = 0 };
fn both() []const Kind { return &[_]Kind{ .red, .green }; }
fn item(old: bool) Item { return .{ .tags = if (old) &[_]Kind{.green} else null, .n = 1 }; }
fn shared() *const Item { return &Item{ .n = 7 }; }
fn anon() *const Item { return &.{ .tags = &.{.red}, .n = 9 }; }
fn stomp(n: u32) u32 { // 把刚才那几层栈写花
    var xs: [64]u32 = undefined;
    for *x, i in xs[0..], [0..) { x.* = n + i as u32 + 77; }
    return xs[n & 63];
}

pub fn main() void {
    io.println($"{name(&.green)} {empty(&.none)} {nothing(&null)} {next(&41)} {maybe(&1.5)} {name(fixed)} {maybe(null)}");
    const a = both();
    const b = item(true);
    const c = shared();
    const d = anon();
    _ = stomp(3);
    io.println($"{a:?} {b.tags.!:?} {item(false).tags:?} {c.n} {d.tags.!:?} {d.n}");
    // 比内容：可改的切片和只读的数组的地址，哪边在前都行
    var buf = [_]u8{ 1, 2 };
    const one: []u8 = buf[0..];
    const two: *const [2]u8 = &[_]u8{ 1, 2 };
    io.println($"{one == &[_]u8{ 1, 2 }} {&[_]u8{ 1, 2 } == one} {one == two} {one == &[_]u8{ 1, 3 }} {two == one} {one != &[_]u8{1}}");
}
