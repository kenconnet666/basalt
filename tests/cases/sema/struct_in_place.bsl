// 就地写的结构体只有字段；带缺省值、方法的，枚举、联合都要先起名字
fn options(o: struct { deep: bool = false, n: i32 }) i32 { // #error(S005): a struct written in place has plain fields only ('NAME: TYPE'); with default values, methods or attributes it needs a name
    return o.n;
}

const Shape = struct {
    kind: enum { round, square }, // #error(S005): an enum type has a name: 'const Name = enum { … };' (only a 'struct' of plain fields can be written in place)
    at: struct { x: f32, y: f32 },
};

fn twice(p: struct { a: i32, a: i32 }) i32 { return p.a; } // #error(S003): field 'a' is declared twice

pub fn main() void {
    _ = options(.{ .deep = true, .n = 1 });
    const p: struct { x: f32, y: f32 } = .{ .x = 1 }; // #error(S002): missing field 'y'
    _ = p;
}
