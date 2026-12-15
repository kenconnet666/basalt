// 没有任何 import 时，内建和派生哈希也要链接同一份字节算法。
// #release
@derive(.hash)
const Key = struct { text: []const u8 };

pub fn main() void {
    const a = Key{ .text = "abc" };
    const b = Key{ .text = "abcd" };
    if (a.hash() != #hash(a.text) or a.hash() == b.hash()) #panic("inconsistent byte hash");
}
