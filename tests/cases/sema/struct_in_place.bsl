// 只有字段的结构体照结构算；带缺省值、方法的，枚举、联合是写的那一处自己的类型：两处写得一样也是两个
fn options(o: struct { deep: bool = false, n: i32 }) i32 {
    return o.n;
}

fn pick(kind: enum { round, square }) i32 {
    return kind as i32;
}

fn other(o: struct { deep: bool = false, n: i32 }) i32 {
    return options(o); // #error(S002): expected options.o, found other.o
}

fn twice(p: struct { a: i32, a: i32 }) i32 { return p.a; } // #error(S003): field 'a' is declared twice

pub fn main() void {
    _ = options(.{ .deep = true, .n = 1 }) + other(.{ .n = 2 });
    _ = pick(.oval); // #error(S012): 'oval'
    const p: struct { x: f32, y: f32 } = .{ .x = 1 }; // #error(S002): missing field 'y'
    _ = p;
}
