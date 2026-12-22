// 类型互相引用时字段的默认值也要写全：算 Node 的 `attrs: Attrs = .{}` 时 Attrs 正解析到一半（Attrs → Handler → Node），
// 以前拿到的是一个字段也没有的 .{ }，造出来的结构体里留着栈上的垃圾
// #output: direct: 7 false 2
// #output: nested: 7 false 9 true
// #output: optional: 7
import std.io;

const Attrs = struct { x: i32 = 7, on: ?*const Handler = null, inner: Inner = .{} };
const Inner = struct { n: i32 = 2, back: ?*const Box = null };
const Handler = struct { call: *fn (*Node) void };
const Node = struct { tag: u8 = 0, attrs: Attrs = .{}, maybe: ?Attrs = .{}, next: ?*const Node = null };
const Box = struct { node: Node = .{ .tag = 9 }, ready: bool = true };

fn soil() u8 {
    var b: [4000]u8 = undefined;
    for *x in &b { x.* = 0xaa; }
    return b[17];
}

fn show(n: Node) void {
    io.println($"direct: {n.attrs.x} {n.attrs.on != null} {n.attrs.inner.n}");
}

fn show_box(b: Box, _: u8) void {
    io.println($"nested: {b.node.attrs.x} {b.node.attrs.on != null} {b.node.tag} {b.ready}");
}

fn make(t: u8) void {
    show(.{ .tag = t });
}

fn make_box(t: u8) void {
    show_box(.{}, t);
}

pub fn main() void {
    _ = soil();
    make(3);
    _ = soil();
    make_box(3);
    const n = Node{ .tag = 1 };
    io.println($"optional: {if (n.maybe) |m| m.x else 0}");
}
