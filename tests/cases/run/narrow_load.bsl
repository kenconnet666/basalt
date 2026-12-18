// 读窄（release 档，bir/narrow.bsl）：按指针 switch 联合、取载荷的字段、嵌套结构体的字段，直接按地址读要的那部分；
// 中间写过内存的照旧先整块读（读到的是写以前的）
// #output: 21 5 9 42
// #output: old 1 new 2
import std.io;
import std.core.mem;
import std.core.fmt;

const Data = union(enum) {
    a: u32,
    b: struct { x: u64, y: u64, z: u64 },
    c,
};

const E = struct {
    span: u64,
    data: Data,
    ty: u32,
};

const Inner = struct { p: u64, q: u64 };
const Outer = struct { k: u32, inner: Inner };

fn f(e: *const E) u64 {
    return switch (e.data) {
        .a => |v| v,
        .b => |s| s.y + s.z,
        .c => e.ty,
    };
}

fn q(o: *const Outer) u64 {
    return o.inner.q;
}

// 先整块读、再写、再取字段：取到的要是写以前的
fn before_write(o: *Outer) u64 {
    const copy = o.*;
    o.inner.p = 2;
    return copy.inner.p;
}

pub fn main() void {
    const m = mem.c_allocator();
    var es = [_]E{
        .{ .span = 1, .data = .{ .b = .{ .x = 1, .y = 2, .z = 3 } }, .ty = 4 },
        .{ .span = 1, .data = .{ .a = 7 }, .ty = 4 },
        .{ .span = 1, .data = .c, .ty = 9 },
    };
    var sum: u64 = 0;
    for *e in &es { sum += f(e); }
    var o = Outer{ .k = 1, .inner = .{ .p = 1, .q = 42 } };
    io.println(fmt.alloc_print(m, $"{sum} {f(&es[0])} {f(&es[2])} {q(&o)}"));
    const old = before_write(&o);
    io.println(fmt.alloc_print(m, $"old {old} new {o.inner.p}"));
}
