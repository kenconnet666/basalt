// 128 位整数的 #ctz、#clz、#pop_count、#byte_swap、#min、#max（自己的后端在 Windows 上按内存里的两段、Linux 上按成对的两格算，和 LLVM 的结果一样）
// #output: 68 3 128 59 124 128 9
// #output: true 8 true -5 3
import std.io;

pub fn main() void {
    const a: u128 = 0x0000_0000_0000_0010_0000_0000_0000_0000;
    const b: u128 = 0x8;
    const c: i128 = -5;
    const d: i128 = 3;
    io.println($"{#ctz(a)} {#ctz(b)} {#ctz(0 as u128)} {#clz(a)} {#clz(b)} {#clz(0 as u128)} {#pop_count(a | b | 0xff)}");
    io.println($"{#byte_swap(b) == (0x08 as u128) << 120} {#min(a, b)} {#max(a, b) == a} {#min(c, d)} {#max(c, d)}");
}
