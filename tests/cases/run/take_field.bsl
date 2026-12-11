// 字段级 take（safety.md 第 1 节）：只交出 scope 变量的一个字段，块结束时只放没交出去的（按 @derive(.deinit) 的顺序：声明的倒序）
// #output: take buf
// #output: free sock
// #output: got buf
// #output: free buf
// #output: nested: take inner.b
// #output: free a
// #output: free head
// #output: got b
// #output: free b
// #output: branch true: take buf
// #output: got buf
// #output: free buf
// #output: free sock
// #output: branch false: nothing taken
// #output: free buf
// #output: free sock
// #output: whole: all three freed
// #output: free buf
// #output: free sock
import std.core.io;

const Res = struct {
    name: []const u8,

    pub fn deinit(self: *Res) void {
        io.print($"free {self.name}\n");
    }
};

@derive(.deinit)
const Conn = struct {
    sock: Res,
    id: u32 = 0,
    buf: Res,
};

@derive(.deinit)
const Inner = struct {
    a: Res,
    b: Res,
};

@derive(.deinit)
const Outer = struct {
    head: Res,
    inner: Inner,
};

fn finish() Res {
    scope conn = Conn{ .sock = .{ .name = "sock" }, .buf = .{ .name = "buf" } };
    io.print("take buf\n");
    return take conn.buf; // 只交出 buf：块结束时只放 sock
}

fn nested() Res {
    scope o = Outer{ .head = .{ .name = "head" }, .inner = .{ .a = .{ .name = "a" }, .b = .{ .name = "b" } } };
    io.print("nested: take inner.b\n");
    return take o.inner.b; // 放 inner.a 和 head
}

fn keep(r: Res) void {
    var x = r;
    io.print($"got {x.name}\n");
    x.deinit();
}

fn branch(c: bool) void {
    scope conn = Conn{ .sock = .{ .name = "sock" }, .buf = .{ .name = "buf" } };
    if (c) {
        io.print("branch true: take buf\n");
        keep(take conn.buf);
    } else {
        io.print("branch false: nothing taken\n");
    }
    _ = conn.id; // 没交出去的字段照常用
}

pub fn main() void {
    keep(finish());
    keep(nested());
    branch(true);
    branch(false);
    {
        scope conn = Conn{ .sock = .{ .name = "sock" }, .buf = .{ .name = "buf" } };
        _ = conn.id;
        io.print("whole: all three freed\n");
    }
}
