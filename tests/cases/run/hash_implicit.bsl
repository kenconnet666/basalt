// 没有任何 import 或内建调用时，派生哈希也要链接字节算法。
// #release
@derive(.hash)
const Key = struct { text: []const u8 };

pub fn main() void {
    const a = Key{ .text = "abc" };
    const b = Key{ .text = "abcd" };
    if (a.hash() == b.hash()) #panic("inconsistent byte hash");
}
