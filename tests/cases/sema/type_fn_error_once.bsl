// 类型函数的体里写错了，头一次用到是在推断泛型参数的类型时（试着解析，报的错会退掉）：照样报出来，只报一遍
import std.io;

const P = struct { x: i32 = 0, y: i32 = 0 };

// 造不出类型的
fn Field(T: type) type {
    comptime var es: [#fields(T).len]#EnumField = undefined;
    comptime {
        for f, i in #fields(T), [0..) { es[i] = .{ .name = f.name, .value = i as i64 }; }
    }
    return #Enum(u8, &es); // #error(S010): '#Enum' takes 1 argument, got 2
}

// 造得出来、体里有别的错的
fn Pair(T: type) type {
    const n: u32 = "two"; // #error(S002): expected u32, found []const u8
    _ = n;
    return struct { a: T, b: T };
}

fn at(xs: []const $T, comptime key: Field(T)) i32 {
    return #field(xs[0], #tag_name(key));
}

fn sum(x: $T, p: Pair(T)) T {
    return x + p.a + p.b;
}

pub fn main() void {
    const ps = [_]P{.{ .x = 3 }};
    io.println($"{at(&ps, .x)} {at(&ps, .y)} {sum(1 as i32, .{ .a = 2, .b = 3 })}");
}
