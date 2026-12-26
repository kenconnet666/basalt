// if (可能出错的值) |*x|：算出来的、const 的只读；里面本来就是指针的写 |x|
const Box = struct { n: i32 };

fn open(n: i32) !Box {
    if (n < 0) return error.bad;
    return .{ .n };
}

fn find(b: *Box) !*Box {
    if (b.n < 0) return error.bad;
    return b;
}

pub fn main() void {
    if (open(1)) |*x| {
        x.n = 2; // #error(S009): constant
    } else |_| {}
    const r = open(1);
    if (r) |*x| {
        x.n = 2; // #error(S009): constant
    } else |_| {}
    var b = Box{ .n = 1 };
    if (find(&b)) |*x| { // #error(S002): already a pointer
        _ = x;
    } else |_| {}
}
