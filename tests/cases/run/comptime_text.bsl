// 编译期一截截拼字符串：comptime var 在反射循环里、comptime 块里，++ 和 $"…" 都行；洞里是文字、整数、bool
// #output: one of fast, slow, odd
// #output: one of fast, slow, odd
// #output: 0:fast 1:slow 2:odd true
// #output: x: f32, y: f32, tag: u8
// #output: fast|slow|odd|
import std.io;

const Speed = enum { fast, slow, odd };
const Point = struct { x: f32, y: f32, tag: u8 };

fn names(T: type) []const u8 {
    comptime var s: []const u8 = "one of ";
    for f, i in #fields(T), [0..) {
        if (i != 0) s = s ++ ", ";
        s = s ++ f.name;
    }
    return s;
}

fn names_too(T: type) []const u8 {
    comptime var s: []const u8 = "";
    for f in #fields(T) { s = $"{s}{if (s.len == 0) "one of " else ", "}{f.name}"; }
    return s;
}

fn numbered(T: type) []const u8 {
    comptime var s: []const u8 = "";
    comptime {
        for f, i in #fields(T), [0..) { s = $"{s}{i}:{f.name} "; }
        const many = #fields(T).len > 2;
        s = $"{s}{many}";
    }
    return s;
}

fn layout(T: type) []const u8 {
    comptime var s: []const u8 = "";
    for f, i in #fields(T), [0..) { s = $"{s}{if (i == 0) "" else ", "}{f.name}: {#type_name(f.type)}"; }
    return s;
}

pub fn main() void {
    io.println(names(Speed));
    io.println(comptime names_too(Speed));
    io.println(numbered(Speed));
    io.println(layout(Point));
    comptime var bars: []const u8 = "";
    for f in #fields(Speed) { bars = bars ++ f.name ++ "|"; }
    io.println(bars);
}
