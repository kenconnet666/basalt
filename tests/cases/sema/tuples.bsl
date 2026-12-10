// 位置元组、没写类型的结构体字面量的编译期检查（syntax.md 第 5.3 节）
// #batch: 3
fn use() void {
    const a = .{ 3, "x" }; // #error(S006): give the tuple element a type
    const b = .{ 1 as i32, 2 as i32 };
    const .{ x } = b; // #error(S002): has 2 elements, the pattern has 1
    const .{ y, z } = 5 as i32; // #error(S002): destructures a tuple, found i32
    _ = b.5; // #error(S012): has no field '5'
    const e = .{ .n = 1 }; // #error(S006): give the field a type
    const f = .{ .n = 1 as u8, .n = 2 as u8 }; // #error(S003): field 'n' is given twice
    const g = .{ .n = 1 as u8, 2 as u8 }; // #error(S002): a struct literal names every field
    _ = f;
    _ = g;
    const xs = [_]i32{ 1, 2 };
    const s = .{ xs[0..], 1 as u8 };
    _ = s == s; // #error(S002): element 0 ([]const i32) has no ==
    _ = b == .{ 1, 2, 3 }; // #error(S002): .{ i32, i32 } has 2 elements, the literal has 3
    _ = a;
    _ = x;
    _ = y;
    _ = z;
    _ = e;
}
