// #output: a:1 c:3
// #output: 7 0
// 编译期就知道是空的 x ?? continue / return：后面的语句在这一轮、这个实例上不查（同 if (…) continue;）
import std.io;

const Mark = struct { n: i32 };

const Tools = struct {
    @Mark(1)
    pub fn a(_: *Tools) i32 { return 1; }
    pub fn b(_: *Tools, _: []const u8) void {} // 没标的：参数不一样，后面的查不过
    @Mark(3)
    pub fn c(_: *Tools) i32 { return 3; }
};

fn mark_of(T: type, comptime name: []const u8) ?Mark {
    if (!#has_method(T, name)) return null;
    return #attr(#field(T, name), Mark);
}

fn first_number(v: $T) i32 {
    const n = comptime number_field(T) ?? return 0;
    return #field(v, n);
}

fn number_field(T: type) ?[]const u8 {
    for f in #fields(T) { if (f.type == i32) return f.name; }
    return null;
}

pub fn main() void {
    var t = Tools{};
    var first = true;
    for d in #decls(Tools) {
        const m = comptime mark_of(Tools, d.name) ?? continue;
        io.print($"{if (first) "" else " "}{d.name}:{#field(Tools, d.name)(&t) + m.n - m.n}");
        first = false;
    }
    io.println("");
    io.println($"{first_number(.{ .name = "x", .count = 7 as i32 })} {first_number(.{ .name = "x" })}");
}
