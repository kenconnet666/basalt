// 语法糖（syntax.md 第 3、4、5.1、5.4、9、11 节）：解构和多个返回值、参数默认值在调用处补上、同类型更新、声明字面量、可选链、字符串 switch
// #output: 10 20 16 white
// #output: 10 20 24 white
// #output: 1 2 3 red
// #output: built ran ran unknown
// #output: 255 128 0
// #output: compact 2
// #output: 上海 未知 未知 3 null
// #output: 1 4 10 4 1 7 9
// #batch: 4
import std.io;

const Color = enum { white, red };

fn draw_text(x: i32, y: i32, size: i32 = 16, color: Color = .white) void {
    io.print($"{x} {y} {size} ");
    io.println(switch (color) {
        .white => "white",
        .red => "red",
    });
}

const Rgb = struct {
    r: u8,
    g: u8,
    b: u8,

    pub fn rgb(r: u8, g: u8, b: u8) Rgb {
        return .{ .r = r, .g = g, .b = b };
    }
};

const ButtonOpts = struct {
    size: u32 = 14,
    gap: u32 = 4,

    pub const compact: ButtonOpts = .{ .gap = 2 };
};

fn run(cmd: []const u8) []const u8 {
    return switch (cmd) {
        "build" => "built",
        "run", "r" => "ran",
        else => "unknown",
    };
}

const Address = struct { city: []const u8 };
const User = struct { address: ?*Address };

fn city_of(user: ?*User) []const u8 {
    return user?.address?.city orelse "未知";
}

fn bounds(xs: []const i32) struct { lo: i32, hi: i32 } {
    var lo = xs[0];
    var hi = xs[0];
    for (xs) |x| {
        if (x < lo) lo = x;
        if (x > hi) hi = x;
    }
    return .{ .lo = lo, .hi = hi };
}

const Style = struct { bg: u32, fg: u32, radius: u32 = 4 };
const base_style = Style{ .bg = 1, .fg = 2 };
const hover_style: Style = .{ ..base_style, .bg = 9 };

fn show(opts: ButtonOpts) void {
    io.println($"compact {opts.gap}");
}

pub fn main() void {
    draw_text(10, 20);
    draw_text(10, 20, 24);
    draw_text(1, 2, 3, .red);
    io.print(run("build"));
    for ([_][]const u8{ "run", "r", "x" }) |cmd| {
        io.print(" ");
        io.print(run(cmd));
    }
    io.println("");
    const c: Rgb = .rgb(255, 128, 0);
    io.println($"{c.r} {c.g} {c.b}");
    show(.compact);
    var addr = Address{ .city = "上海" };
    var u1 = User{ .address = &addr };
    var u2 = User{ .address = null };
    io.print(city_of(&u1));
    io.print(" ");
    io.print(city_of(&u2));
    io.print(" ");
    io.print(city_of(null));
    const word: ?[]const u8 = "abc";
    const none: ?[]const u8 = null;
    io.print($" {word?.len orelse 0}");
    io.println(if (none?.len) |_| " has" else " null");
    var xs = [_]i32{ 3, 1, 4, 2 };
    const .{ .lo, .hi = top } = bounds(xs[0..]);
    var .{ .bg, .radius } = hover_style;
    bg += 1;
    const pressed: Style = .{ ..base_style, .fg = 7 };
    io.println($"{lo} {top} {bg} {radius} {pressed.bg} {pressed.fg} {hover_style.bg}");
}
