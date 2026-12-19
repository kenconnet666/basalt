// 只在写入后读取，单独对照聚合字段、标量、切片和嵌套数组。
import std.io;

const Buffer = struct {
    data: [4096]u8 = undefined,
    used: u32,
    view: []const u8 = undefined,
    tag: u16 = undefined,
};

@inline(.never)
fn create(n: u32) Buffer {
    return .{ .used = n };
}

@inline(.never)
fn rows(n: u8) [3][2]u8 {
    return .{ .{ n, n }, undefined, .{ n, n } };
}

@inline(.never)
fn consume(n: u32) u32 {
    var buf = create(n);
    buf.data[0] = 2;
    buf.tag = 3;
    buf.view = "A";
    var items = rows(4);
    items[1] = .{ 5, 6 };
    return buf.used + buf.data[0] + buf.tag + buf.view[0] + items[1][0] + items[2][1];
}

pub fn main() void {
    if (consume(1) != 80) unreachable;
    io.println("initializers ok");
}
