// 字段级 take 的错（safety.md 第 1 节）：交出去以后再用、整个变量再用、手写的 deinit、不是 scope 变量、字段没什么可放的
const Res = struct {
    n: u32 = 0,

    pub fn deinit(self: *Res) void {
        self.n = 0;
    }
};

@derive(.deinit)
const Conn = struct {
    sock: Res,
    buf: Res,
    id: u32 = 0,
};

const Manual = struct {
    a: Res,

    pub fn deinit(self: *Manual) void {
        self.a.deinit();
    }
};

fn sink(r: Res) void {
    var x = r;
    x.deinit();
}

fn use_conn(c: *Conn) void {
    _ = c.id;
}

fn errors() void {
    scope c = Conn{ .sock = .{}, .buf = .{} };
    sink(take c.buf);
    _ = c.buf.n; // #error(S022): 'c.buf' was handed over earlier on this path
    _ = c.id; // 没交出去的字段照常用

    scope m = Manual{ .a = .{} };
    sink(take m.a); // #error(S022): needs 'Manual' to get its 'deinit' from '@derive(.deinit)'

    var plain = Conn{ .sock = .{}, .buf = .{} };
    defer plain.deinit();
    sink(take plain.buf); // #error(S022): 'plain' is not a scope variable

    scope d = Conn{ .sock = .{}, .buf = .{} };
    _ = take d.id; // #error(S022): has nothing to release
}

fn whole_use() void {
    scope c = Conn{ .sock = .{}, .buf = .{} };
    sink(take c.buf);
    use_conn(&c); // #error(S022): 'c.buf' was handed over earlier on this path
}

fn twice() void {
    scope c = Conn{ .sock = .{}, .buf = .{} };
    sink(take c.sock);
    sink(take c.sock); // #error(S022): 'c.sock' was handed over earlier on this path
}

pub fn main() void {
    errors();
    whole_use();
    twice();
}
