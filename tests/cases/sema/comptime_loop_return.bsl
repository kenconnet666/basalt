// 编译期展开的循环里某一轮 return 了：后面的在这个实例上走不到，不报 S104（同编译期就知道条件的 if）；'undefined as T' 有类型可落
const Pair = struct { a: i32 = 0, b: []const u8 = "" };

fn TypeOfField(T: type, comptime name: []const u8) type {
    for f in #fields(T) { if (f.name == name) return f.type; }
    #compile_error("no such field");
}

fn index_of_field(T: type, comptime name: []const u8) usize {
    for f, i in #fields(T), [0..) { if (f.name == name) return i; }
    return 99;
}

fn plain(xs: []const i32) i32 {
    for x in xs { if (x > 3) return x; }
    return 0;
    _ = xs.len; // #error(S104): this code is never reached
}

pub fn main() void {
    const x: TypeOfField(Pair, "b") = "text";
    const p = undefined as *const Pair;
    const n: #TypeOf((undefined as Pair).a) = 1;
    _ = .{ x, p, n, index_of_field(Pair, "a"), plain(&.{1}) };
}
