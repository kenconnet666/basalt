// 编译期调自己、每次都拿一个新造的类型：没完没了，报错停下（以前栈溢出；2027-01-01，随机改出来的）
fn tags(T: type) u32 {
    const Both = struct { a: T, b: T };
    const folded = comptime tags(Both); // #error(S028): the arguments of 'tags' keep growing
    return folded + 1;
}

fn down(comptime n: u32) u32 { // 有尽头的照常
    if (n == 0) return 0;
    const rest = comptime down(n - 1);
    return rest + n;
}

fn again(T: type) void { // 跑起来才调的也一样
    const Both = struct { a: T, b: T };
    again(Both); // #error(S028): the arguments of 'again' keep growing
}

pub fn main() void {
    again(u8);
    _ = tags(u8);
    _ = down(20);
}
