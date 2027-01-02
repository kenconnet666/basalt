// comptime A and f(T)：右边算得出来的也在编译期算，走不到的那一支不查（2027-01-01 写语言服务那一层撞到的）
import std.io;

fn is_text(V: type) bool { return #type_kind(V) == .slice and #elem(V) == u8; }

fn first(v: $V) []const u8 {
    if (comptime #type_kind(V) == .slice and is_text(#elem(V))) return v[0];
    return "not text";
}

fn named(comptime name: []const u8, v: $V) []const u8 {
    if (comptime #type_kind(V) == .slice and is_text(#elem(V)) and name == "x") return v[0]
    else if (comptime #type_kind(V) == .int or is_text(V)) return "plain"
    else return "other";
}

fn big(n: u32) bool { return n > 10; }

fn mixed(v: $V, n: u32) []const u8 {
    if (comptime #type_kind(V) == .int and big(n + v)) return "big"; // 右边到运行时才知道
    return "small";
}

pub fn main() void {
    const numbers = [_]u32{1};
    const words = [_][]const u8{"hi"};
    io.println($"{first(numbers[0..])}, {first(words[0..])}");
    io.println($"{named("x", words[0..])}, {named("y", words[0..])}, {named("x", 3 as u32)}, {named("y", "s")}");
    io.println($"{mixed(1 as u8, 10)}, {mixed(1 as u8, 3)}");
}

// #output: not text, hi
// #output: hi, other, plain, plain
// #output: big, small
