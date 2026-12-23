// 地址逃逸（S031，safety.md 第 2 节）：里层 { } 的局部变量、&.{ … } 的临时值的地址存进外层的变量，出了那个块再读它就悬空
const Holder = struct {
    p: ?*const u32 = null,
    ids: []const u32 = &.{},
    n: u32 = 0,
};

fn block_local(c: bool) u32 {
    var zero: u32 = 0;
    var p: *const u32 = &zero;
    if (c) {
        var inner: u32 = 7;
        inner += 1;
        p = &inner;
    }
    zero += 1;
    return p.*; // #error(S031): 'p' still points into 'inner', a variable of a block that has ended
}

// 有运行时的值的 &.{ … } 是它所在的块的栈上的临时数组（2026-12-23：调试适配器停在断点时报的编号这样丢过）
fn block_temp(n: u32) usize {
    var ids: []const u32 = &.{};
    switch (n) {
        0 => {},
        else => {
            ids = &.{ n, n + 1 };
        },
    }
    return ids.len; // #error(S031): 'ids' still points at a temporary of a block that has ended
}

// 存在字段里：读别的字段不报，整个交出去、读那个字段才报
fn block_field(n: u32) Holder {
    var h = Holder{};
    for k in [0..n) {
        var x: u32 = k;
        x += 1;
        h.p = &x;
        h.n += h.p.!.*; // 还在块里：好的
    }
    if (h.n == 0) return .{};
    return h; // #error(S031): 'h' still points into 'x'
}

fn block_field_read(n: u32) u32 {
    var h = Holder{};
    if (n != 0) {
        h.ids = &.{ n, n };
    }
    return h.ids[0]; // #error(S031): 'h' still points at a temporary
}

// 不报的：块里用完；出了块先存了别的值；同一层的变量；常量的 &.{ … } 是只读数据
fn block_ok(n: u32) u32 {
    var a: u32 = n;
    var p: *const u32 = &a;
    var ids: []const u32 = &.{};
    var h = Holder{};
    while (a < 100) {
        var x: u32 = 1;
        x += n;
        p = &x;
        a += p.*;
        ids = &.{ 1, 2, 3 };
        h.ids = &.{ n, x };
        a += h.ids[1] + 100;
    }
    p = &a;
    h.ids = ids;
    return p.* + ids[0] + h.ids[0];
}

// 经悬空的指针、切片写，复合赋值（先读）：同读一样报；写别的字段不报
const Out = struct { buf: []u32 = &.{}, n: u32 = 0 };

fn block_write(c: bool) u32 {
    var zero: u32 = 0;
    var p: *u32 = &zero;
    if (c) {
        var inner: u32 = 7;
        inner += 1;
        p = &inner;
    }
    p.* = 3; // #error(S031): 'p' still points into 'inner'
    return zero;
}

fn block_write_slice(n: u32) u32 {
    var w = Out{};
    if (n != 0) {
        var tmp = [_]u32{ n, n };
        w.buf = tmp[0..2];
        w.n = w.buf[1];
    }
    w.n += 1;
    w.buf[0] = 1; // #error(S031): 'w' still points into 'tmp'
    return w.n;
}

fn block_compound(c: bool) u32 {
    var zero: u32 = 0;
    var p: *u32 = &zero;
    if (c) {
        var inner: u32 = 7;
        inner += 1;
        p = &inner;
    }
    p.* += 3; // #error(S031): 'p' still points into 'inner'
    return zero;
}

pub fn main() void {
    _ = block_write(true);
    _ = block_write_slice(1);
    _ = block_compound(true);
    _ = block_local(true);
    _ = block_temp(3);
    _ = block_field(2);
    _ = block_field_read(1);
    _ = block_ok(1);
}
