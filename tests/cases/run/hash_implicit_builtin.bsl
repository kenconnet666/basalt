// 没有任何 import 或派生声明时，内建哈希也要链接字节算法。
// #release
pub fn main() void {
    const a: []const u8 = "abc";
    const b: []const u8 = "abcd";
    if (#hash(a) == #hash(b)) #panic("inconsistent byte hash");
}
