// 字段的默认值写成 comptime f(T)、f 里又用到别的类型：等类型都解析完再算（中途要用到的当场算）。
// 以前按解析的先后，有时报“Dim has no field 'kind'”，有时悄悄少写字段、读到栈上的垃圾
// #output: 0 0 0 | 1 1 | 4
import std.io;

fn default_of(T: type) T {
    if (T == f32) return 0;
    if (T == Dim) return .{ .kind = .auto };
    return .{};
}

const Rect(T: type) = struct {
    left: T = comptime default_of(T),
    right: T = comptime default_of(T),
};

const Style = struct {
    size: Dim = .{ .kind = .auto },
    inset: Rect(Dim) = .{ .left = .{ .kind = .auto }, .right = .{ .kind = .auto } },
    row: Rect(Place) = .{},
    column: Rect(Place) = .{},
    gap: f32 = 4,
};

const Place = struct {
    const Kind = enum { auto, line, span };

    kind: Kind = .auto,
    value: i16 = 0,
};

const Dim = struct {
    const Kind = enum { length, auto };

    kind: Kind = .length,
    value: f32 = 0,

    pub const auto_dim = Dim{ .kind = .auto };
};

fn soil() u8 {
    var b: [4000]u8 = undefined;
    for *x in &b { x.* = 0xaa; }
    return b[17];
}

fn show(s: Style) void {
    io.println(
        $"{s.row.right.kind as u32} {s.column.right.kind as u32} {s.column.right.value} | {s.inset.left.kind as u32} {s.inset.right.kind as u32} | {s.gap}"
    );
}

fn make(size: Dim) void {
    show(.{ .size = size });
}

pub fn main() void {
    _ = soil();
    make(Dim.auto_dim);
}
