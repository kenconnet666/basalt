// 判空收窄到字段路径（用户 2026-12-25 定）：x.f != null 以后 x.f 读起来是里面的值——同一个条件的后半、判过的块里、
// 先 == null 退出以后；路径是纯字段（经指针也行），要可空值本身的地方（== null、??、?.、.!、赋值的左边、&）照旧
// #output: 3 7 none 5 4 9 2 6
// #output: 11 0 1 8 3
import std.io;

const Inner = struct { n: i32, next: ?*Inner = null };
const Box = struct { inner: ?Inner = null, count: ?i32 = null, call: ?*const fn(i32) i32 = null };
const Outer = struct { box: Box = .{}, link: ?*Box = null };

fn twice(n: i32) i32 {
    return n * 2;
}

// 同一个条件的后半
fn same_cond(b: Box) i32 {
    if (b.inner != null and b.inner.n > 2) return b.inner.n;
    return -1;
}

// 判过的块里；经指针
fn in_block(b: *const Box) i32 {
    if (b.count != null) {
        const k = b.count + 2;
        return k;
    }
    return -1;
}

// 先退出
fn guard(b: *Box) []const u8 {
    if (b.inner == null) return "none";
    return if (b.inner.n > 0) "some" else "zero";
}

// 两层的路径、路径中间也判过
fn deep(o: *const Outer) i32 {
    if (o.link != null and o.link.count != null) return o.link.count;
    if (o.box.count != null) return o.box.count + 1;
    return 0;
}

// 字段里的函数指针判过就能调
fn through(b: Box, x: i32) i32 {
    if (b.call != null) return b.call(x);
    return x;
}

// or 的另一边、else 那一支
fn either(b: Box) i32 {
    if (b.count == null or b.count < 0) return 9;
    return b.count;
}

// 赋了值就不算数了：再判一次
fn reassigned(b: *Box) i32 {
    if (b.count == null) return -1;
    var total = b.count; // i32
    b.count = null; // 赋值的左边还是可空的那个字段
    if (b.count != null) total += b.count;
    b.count = 4;
    if (b.count != null) total += b.count;
    return total;
}

// 要可空值本身的写法照旧
fn kept(b: *Box) i32 {
    if (b.count != null) {
        const again = b.count ?? 0; // ?? 的左边是 ?i32
        const p: *?i32 = &b.count; // & 取的是字段自己
        p.* = again + 1;
        if (b.count == null) return -1;
        return b.count;
    }
    return 0;
}

// 路径的最后一步是解引用的（p.*）也收窄（narrow_joined.bsl）；写 p.*.! 照样行
fn lowest(best: *?i32, n: i32) void {
    if (best.* == null or n < best.*.!) best.* = n;
}

pub fn main() void {
    var b = Box{ .inner = .{ .n = 3 }, .count = 5 };
    io.print($"{same_cond(b)} {in_block(&b)} ");
    var empty = Box{};
    io.print($"{guard(&empty)} ");
    const o = Outer{ .box = .{ .count = 4 }, .link = &b };
    const lone = Outer{ .box = .{ .count = 3 } };
    io.print($"{deep(&o)} {deep(&lone)} {either(empty)} ");
    b.call = twice;
    io.println($"{through(empty, 2)} {through(b, 3)}");
    var r = Box{ .count = 7 };
    io.print($"{reassigned(&r)} ");
    var z = Box{};
    var k = Box{ .count = 0 };
    var low: ?i32 = null;
    lowest(&low, 5);
    lowest(&low, 3);
    lowest(&low, 8);
    io.println($"{kept(&z)} {kept(&k)} {either(.{ .count = 8 })} {low ?? -1}");
}
