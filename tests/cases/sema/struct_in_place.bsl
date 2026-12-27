// 就地写的结构体只有字段；带缺省值、方法的，枚举、联合都要先起名字（或者写在字段上：是那个字段自己的类型）
fn options(o: struct { deep: bool = false, n: i32 }) i32 { // #error(S005): a struct written here has plain fields only ('NAME: TYPE'); with default values, methods or attributes it needs a name
    return o.n;
}

fn pick(kind: enum { round, square }) i32 { // #error(S005): an enum type has a name: 'const Name = enum { … };' (written in place it goes on a field: 'state: enum { … }')
    return kind as i32;
}

fn twice(p: struct { a: i32, a: i32 }) i32 { return p.a; } // #error(S003): field 'a' is declared twice

pub fn main() void {
    _ = options(.{ .deep = true, .n = 1 });
    const p: struct { x: f32, y: f32 } = .{ .x = 1 }; // #error(S002): missing field 'y'
    _ = p;
}
